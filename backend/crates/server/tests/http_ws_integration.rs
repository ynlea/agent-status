use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use core_types::command::{
    BatchUpgradeRequest, BatchUpgradeResponse, BatchUpgradeTarget, CommandPayload,
    CommandProgressRequest, CommandStage, CommandStatus, CommandType, CommandsPullRequest,
    CommandsPullResponse, EnqueueCommandRequest, EnqueueCommandResponse, MachineCommand,
    ReleaseInfoResponse, COMMAND_APP_MONITOR,
};
use core_types::common::{now_timestamp_ms, HEADER_AUTH_KEY, HEADER_LEGACY_AUTH_KEY};
use core_types::local::LocalServerReadyInfo;
use core_types::mcp::{
    McpAnalyticsResponse, McpCallStatus, McpCallSummary, McpCallsListResponse, McpConfigSnapshot,
    McpConfigSyncEnvelope, McpEntryTokenUpsertRequest, McpEntryTokensListResponse,
    McpGatewayReportRequest, McpGatewayState, McpMachineSummary, McpMutationResponse,
    McpSecretUpsertRequest,
};
use core_types::quota::{
    AgentQuotaSnapshot, QuotaBucket, QuotaListResponse, QuotaReportRequest, QuotaStatus,
    QuotaWindowKind, QuotaWindowUsageBucketSpec, QuotaWindowUsageRequest, QuotaWindowUsageResponse,
};
use core_types::session::{
    CreatePairingTokenRequest, ExchangePairingTokenRequest, ExchangePairingTokenResponse,
    MachineListResponse, PairingTokenResponse, RenameMachineRequest, ReportRequest, ReportResponse,
    Session, SessionHistoryResponse, SessionState, StateConfidence,
};
use core_types::skill::{
    SkillAuditSeverity, SkillAuditSummary, SkillBundleUploadResponse, SkillConfigSyncEnvelope,
    SkillInstallRequest, SkillMutationResponse, SkillOrigin, SkillScope,
};
use core_types::usage::{
    ModelPricingResponse, UsageBreakdownResponse, UsageEvent, UsageEventsResponse,
    UsageHeatmapResponse, UsageRankingsResponse, UsageReportRequest, UsageReportResponse,
    UsageRhythmResponse, UsageSummaryResponse, UsageTrendsResponse,
};
use core_types::ws::{WsEnvelope, WsEvent};
use server::{
    build_router, AppState, LocalEmbeddedServer, LocalServerOptions, RealtimeHub, ServerConfig,
};
use sha2::{Digest, Sha256};
use store::SqliteStore;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

const TEST_KEY: &str = "test-pre-shared-key-v2-alpha";
const TEST_SECRET_KEY: &str = "test-vault-master-secret-key-0123456789";

struct TestHarness {
    base_url: String,
    addr: SocketAddr,
    client: reqwest::Client,
    state: Arc<AppState>,
    _tmp_dir: tempfile::TempDir,
    shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
    server_task: Option<tokio::task::JoinHandle<()>>,
}

impl TestHarness {
    async fn start(
        release_base_url: Option<String>,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let tmp_dir = tempfile::tempdir()?;
        let db_path = tmp_dir.path().join("qingya-test.db");
        let store = Arc::new(SqliteStore::open(&db_path)?.with_secret_key(TEST_SECRET_KEY)?);

        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;
        let base_url = format!("http://{addr}");

        let cfg = ServerConfig {
            listen_addr: addr.to_string(),
            auth_key: String::from(TEST_KEY),
            secret_key: Some(String::from(TEST_SECRET_KEY)),
            db_path,
            public_url: Some(base_url.clone()),
            release_repo: String::from("ynlea/agent-status"),
            release_cache_dir: tmp_dir.path().join("releases-cache"),
            release_base_url,
            pricing_sync_openrouter: false,
            pricing_sync_litellm: false,
            pricing_sync_on_start: false,
            ..ServerConfig::default()
        };

        let state = Arc::new(AppState::new(store, cfg));
        let router = build_router(Arc::clone(&state));
        let (tx, rx) = tokio::sync::oneshot::channel::<()>();

        let server_task = tokio::spawn(async move {
            let res = axum::serve(
                listener,
                router.into_make_service_with_connect_info::<SocketAddr>(),
            )
            .with_graceful_shutdown(async {
                if let Err(err) = rx.await {
                    tracing::debug!(error = %err, "test shutdown signal dropped");
                }
            })
            .await;
            if let Err(err) = res {
                tracing::error!(error = %err, "test server exited with error");
            }
        });

        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()?;

        Ok(Self {
            base_url,
            addr,
            client,
            state,
            _tmp_dir: tmp_dir,
            shutdown_tx: Some(tx),
            server_task: Some(server_task),
        })
    }

    fn url(&self, path: &str) -> String {
        format!("{}{path}", self.base_url)
    }

    async fn stop(mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            if tx.send(()).is_err() {
                tracing::debug!("test server already stopped");
            }
        }
        self.state.hub.close_all();
        if let Some(task) = self.server_task.take() {
            if let Err(err) = task.await {
                tracing::debug!(error = %err, "test server task join error");
            }
        }
    }
}

/// 最小纯 Rust RFC 6455 WebSocket 测试客户端（仅用于验证真实 TCP 101 升级与文本帧收发）。
struct MiniWsClient {
    stream: TcpStream,
    buf: Vec<u8>,
}

impl MiniWsClient {
    async fn connect(
        addr: SocketAddr,
        path_and_query: &str,
        bearer_key: &str,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let mut stream = TcpStream::connect(addr).await?;
        let req = format!(
            "GET {path_and_query} HTTP/1.1\r\n\
             Host: {addr}\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
             Sec-WebSocket-Version: 13\r\n\
             Authorization: Bearer {bearer_key}\r\n\r\n"
        );
        stream.write_all(req.as_bytes()).await?;

        let mut raw = Vec::new();
        let mut tmp = [0_u8; 1024];
        let header_end = loop {
            let n = tokio::time::timeout(Duration::from_secs(3), stream.read(&mut tmp)).await??;
            if n == 0 {
                return Err("eof before websocket handshake completed".into());
            }
            if let Some(slice) = tmp.get(..n) {
                raw.extend_from_slice(slice);
            }
            if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                break pos + 4;
            }
        };

        let header_str = std::str::from_utf8(raw.get(..header_end).unwrap_or_default())?;
        if !header_str.starts_with("HTTP/1.1 101") {
            return Err(format!("expected 101 Switching Protocols, got: {header_str}").into());
        }
        let leftover = raw.get(header_end..).unwrap_or_default().to_vec();
        Ok(Self {
            stream,
            buf: leftover,
        })
    }

    async fn read_exact_buffered(
        &mut self,
        len: usize,
        timeout: Duration,
    ) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
        let mut tmp = [0_u8; 2048];
        while self.buf.len() < len {
            let n = tokio::time::timeout(timeout, self.stream.read(&mut tmp)).await??;
            if n == 0 {
                return Err("unexpected websocket eof".into());
            }
            if let Some(slice) = tmp.get(..n) {
                self.buf.extend_from_slice(slice);
            }
        }
        let rest = self.buf.split_off(len);
        let out = std::mem::replace(&mut self.buf, rest);
        Ok(out)
    }

    async fn next_text_envelope(
        &mut self,
        timeout: Duration,
    ) -> Result<WsEnvelope, Box<dyn std::error::Error>> {
        loop {
            let hdr = self.read_exact_buffered(2, timeout).await?;
            let b0 = *hdr.first().ok_or("missing ws b0")?;
            let b1 = *hdr.get(1).ok_or("missing ws b1")?;
            let opcode = b0 & 0x0F;
            let len_code = (b1 & 0x7F) as usize;
            let payload_len = if len_code < 126 {
                len_code
            } else if len_code == 126 {
                let ext = self.read_exact_buffered(2, timeout).await?;
                u16::from_be_bytes([
                    *ext.first().ok_or("missing len0")?,
                    *ext.get(1).ok_or("missing len1")?,
                ]) as usize
            } else {
                let ext = self.read_exact_buffered(8, timeout).await?;
                let mut arr = [0_u8; 8];
                for (dst, src) in arr.iter_mut().zip(ext.iter()) {
                    *dst = *src;
                }
                u64::from_be_bytes(arr) as usize
            };
            let payload = self.read_exact_buffered(payload_len, timeout).await?;
            if opcode == 0x01 {
                let env: WsEnvelope = serde_json::from_slice(&payload)?;
                return Ok(env);
            }
            if opcode == 0x08 {
                return Err("websocket closed by server".into());
            }
        }
    }
}

#[tokio::test]
async fn auth_public_scripts_and_one_time_pairing_work() -> Result<(), Box<dyn std::error::Error>> {
    let h = TestHarness::start(None).await?;

    // 1. 匿名健康检查与 OpenAPI / 安装脚本
    let health_resp = h.client.get(h.url("/healthz")).send().await?;
    assert_eq!(health_resp.status(), reqwest::StatusCode::OK);

    let openapi_resp = h.client.get(h.url("/api/v2/openapi.json")).send().await?;
    assert_eq!(openapi_resp.status(), reqwest::StatusCode::OK);
    let openapi_val: serde_json::Value = openapi_resp.json().await?;
    assert!(openapi_val
        .get("paths")
        .and_then(|p| p.get("/api/v2/install.ps1"))
        .is_some());

    let sh_resp = h.client.get(h.url("/api/v2/install.sh")).send().await?;
    assert_eq!(sh_resp.status(), reqwest::StatusCode::OK);
    let sh_body = sh_resp.text().await?;
    assert!(sh_body.contains("#!/usr/bin/env bash"));

    let ps1_resp = h.client.get(h.url("/api/v2/install.ps1")).send().await?;
    assert_eq!(ps1_resp.status(), reqwest::StatusCode::OK);
    let ps1_bytes = ps1_resp.bytes().await?;
    assert!(ps1_bytes.starts_with(&[0xEF, 0xBB, 0xBF]));

    // 2. 鉴权失败返回标准 ErrorBody + 401
    let unauth = h.client.get(h.url("/api/v2/machines")).send().await?;
    assert_eq!(unauth.status(), reqwest::StatusCode::UNAUTHORIZED);
    let err_json: serde_json::Value = unauth.json().await?;
    assert_eq!(
        err_json
            .get("error")
            .and_then(|e| e.get("code"))
            .and_then(serde_json::Value::as_str),
        Some("unauthorized")
    );

    // 3. 四种合法鉴权入口：Bearer、X-Qingya-Key、X-Agent-Status-Key、?key=
    assert_eq!(
        h.client
            .get(h.url("/api/v2/machines"))
            .bearer_auth(TEST_KEY)
            .send()
            .await?
            .status(),
        reqwest::StatusCode::OK
    );
    assert_eq!(
        h.client
            .get(h.url("/api/v2/machines"))
            .header(HEADER_AUTH_KEY, TEST_KEY)
            .send()
            .await?
            .status(),
        reqwest::StatusCode::OK
    );
    assert_eq!(
        h.client
            .get(h.url("/api/v2/machines"))
            .header(HEADER_LEGACY_AUTH_KEY, TEST_KEY)
            .send()
            .await?
            .status(),
        reqwest::StatusCode::OK
    );
    assert_eq!(
        h.client
            .get(h.url(&format!("/api/v2/machines?key={TEST_KEY}")))
            .send()
            .await?
            .status(),
        reqwest::StatusCode::OK
    );

    // 4. 非法 JSON 与未知路由返回标准 ErrorBody
    let bad_json = h
        .client
        .post(h.url("/api/v2/report"))
        .bearer_auth(TEST_KEY)
        .header("content-type", "application/json")
        .body("{not-valid-json")
        .send()
        .await?;
    assert_eq!(bad_json.status(), reqwest::StatusCode::BAD_REQUEST);
    let bad_body: serde_json::Value = bad_json.json().await?;
    assert_eq!(
        bad_body
            .get("error")
            .and_then(|e| e.get("code"))
            .and_then(serde_json::Value::as_str),
        Some("bad_json")
    );

    let missing = h
        .client
        .get(h.url("/api/v2/non-existent-route"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?;
    assert_eq!(missing.status(), reqwest::StatusCode::NOT_FOUND);

    // 5. 10 分钟一次性配对：创建 -> 匿名兑换成功 -> 重放被拒（401）
    let create_tok: PairingTokenResponse = h
        .client
        .post(h.url("/api/v2/pairing/tokens"))
        .bearer_auth(TEST_KEY)
        .json(&CreatePairingTokenRequest {
            label: Some(String::from("Dev Workstation")),
            ttl_seconds: Some(600),
        })
        .send()
        .await?
        .json()
        .await?;
    assert!(create_tok.token.starts_with("pt_"));
    assert!(create_tok.linux_cmd.contains(&create_tok.token));
    assert!(create_tok.windows_cmd.contains(&create_tok.token));

    let exch_resp = h
        .client
        .post(h.url("/api/v2/pairing/exchange"))
        .json(&ExchangePairingTokenRequest {
            token: create_tok.token.clone(),
            machine_id: Some(String::from("m-pair-1")),
            machine_name: Some(String::from("ubuntu-box")),
            platform: Some(String::from("linux")),
            arch: Some(String::from("amd64")),
        })
        .send()
        .await?;
    assert_eq!(exch_resp.status(), reqwest::StatusCode::OK);
    let exch: ExchangePairingTokenResponse = exch_resp.json().await?;
    assert_eq!(exch.key, TEST_KEY);
    assert_eq!(exch.machine_id, "m-pair-1");

    // 重放同一一次性令牌必须返回 401
    let replay = h
        .client
        .post(h.url("/api/v2/pair"))
        .json(&ExchangePairingTokenRequest {
            token: create_tok.token,
            machine_id: Some(String::from("m-pair-2")),
            machine_name: None,
            platform: None,
            arch: None,
        })
        .send()
        .await?;
    assert_eq!(replay.status(), reqwest::StatusCode::UNAUTHORIZED);

    h.stop().await;
    Ok(())
}

#[tokio::test]
async fn report_ws_root_vs_subagent_notifications_and_machine_lifecycle(
) -> Result<(), Box<dyn std::error::Error>> {
    let h = TestHarness::start(None).await?;
    let mut ws = MiniWsClient::connect(h.addr, "/api/v2/ws", TEST_KEY).await?;

    let now_ms = now_timestamp_ms();
    let report = ReportRequest {
        machine_id: String::from("m-ws-1"),
        machine_name: String::from("orig-host"),
        platform: String::from("linux"),
        arch: Some(String::from("amd64")),
        version: Some(String::from("2.0.0")),
        binary_sha256: None,
        reported_at_ms: now_ms,
        full_snapshot: true,
        mcp_gateway: None,
        sessions: vec![
            Session {
                machine_id: String::from("m-ws-1"),
                machine_name: Some(String::from("orig-host")),
                agent: String::from("claude"),
                session_id: String::from("root-1"),
                display_name: String::from("Root Task"),
                state: SessionState::Confirm,
                confidence: StateConfidence::Exact,
                attention_reason: Some(String::from("permission_prompt")),
                message: Some(String::from("Allow bash?")),
                cwd: Some(String::from("/repo")),
                last_assistant_message: None,
                parent_session_id: None,
                source: Some(String::from("hook")),
                updated_at_ms: now_ms,
                started_at_ms: Some(now_ms - 5_000),
                real_usage: 1200,
            },
            Session {
                machine_id: String::from("m-ws-1"),
                machine_name: Some(String::from("orig-host")),
                agent: String::from("claude"),
                session_id: String::from("sub-1"),
                display_name: String::from("Subagent Task"),
                state: SessionState::Done,
                confidence: StateConfidence::Exact,
                attention_reason: None,
                message: Some(String::from("sub done")),
                cwd: Some(String::from("/repo")),
                last_assistant_message: None,
                parent_session_id: Some(String::from("root-1")),
                source: Some(String::from("hook")),
                updated_at_ms: now_ms,
                started_at_ms: Some(now_ms - 2_000),
                real_usage: 400,
            },
        ],
    };

    let resp: ReportResponse = h
        .client
        .post(h.url("/api/v2/report"))
        .bearer_auth(TEST_KEY)
        .json(&report)
        .send()
        .await?
        .json()
        .await?;
    assert!(resp.ok);
    assert_eq!(resp.changed, 2);

    // 收集广播帧：应收到 machine_online、2 条 session_upsert、仅 1 条根会话 notification（子代理静默）
    let mut got_online = false;
    let mut upsert_ids = Vec::new();
    let mut notify_ids = Vec::new();
    for _ in 0..4 {
        let env = ws.next_text_envelope(Duration::from_secs(2)).await?;
        match env.event {
            WsEvent::MachineOnline(m) => {
                assert_eq!(m.machine_id, "m-ws-1");
                got_online = true;
            }
            WsEvent::SessionUpsert(s) => upsert_ids.push(s.session_id),
            WsEvent::Notification(n) => notify_ids.push(n.session_id),
            _ => {}
        }
    }
    assert!(got_online);
    assert_eq!(upsert_ids.len(), 2);
    assert_eq!(notify_ids, vec![String::from("root-1")]);

    // 重命名锁定后，后续旧主机名心跳不得覆盖自定义名称
    let rename_resp = h
        .client
        .patch(h.url("/api/v2/machines/m-ws-1"))
        .bearer_auth(TEST_KEY)
        .json(&RenameMachineRequest {
            machine_name: String::from("Production GPU"),
        })
        .send()
        .await?;
    assert_eq!(rename_resp.status(), reqwest::StatusCode::OK);

    let _ = h
        .client
        .post(h.url("/api/v2/report"))
        .bearer_auth(TEST_KEY)
        .json(&report)
        .send()
        .await?;
    let list: MachineListResponse = h
        .client
        .get(h.url("/api/v2/machines"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    let m = list
        .machines
        .iter()
        .find(|m| m.machine_id == "m-ws-1")
        .ok_or("machine m-ws-1 not found")?;
    assert_eq!(m.machine_name, "Production GPU");
    assert!(m.name_locked);

    // 删除设备并校验级联移除
    let del_resp = h
        .client
        .delete(h.url("/api/v2/machines/m-ws-1"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?;
    assert_eq!(del_resp.status(), reqwest::StatusCode::OK);
    let after: MachineListResponse = h
        .client
        .get(h.url("/api/v2/machines"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert!(after.machines.is_empty());

    h.stop().await;
    Ok(())
}

#[tokio::test]
async fn usage_analytics_quotas_and_commands_releases_flow() -> Result<(), Box<dyn std::error::Error>>
{
    // 准备本地软件源镜像目录
    let mirror_dir = tempfile::tempdir()?;
    std::fs::write(mirror_dir.path().join("VERSION"), "2.3.0\n")?;
    let bin_bytes = b"ELF-mock-qingya-linux-amd64-v2.3.0";
    std::fs::write(mirror_dir.path().join("qingya-linux-amd64"), bin_bytes)?;
    let expected_bin_sha = hex::encode(Sha256::digest(bin_bytes));

    let h = TestHarness::start(Some(mirror_dir.path().to_string_lossy().into_owned())).await?;
    let now_ms = now_timestamp_ms();

    // 先注册设备
    let _ = h
        .client
        .post(h.url("/api/v2/report"))
        .bearer_auth(TEST_KEY)
        .json(&ReportRequest {
            machine_id: String::from("m-ops-1"),
            machine_name: String::from("ops-node"),
            platform: String::from("linux"),
            arch: Some(String::from("amd64")),
            version: Some(String::from("2.0.0")),
            binary_sha256: None,
            sessions: Vec::new(),
            reported_at_ms: now_ms,
            full_snapshot: true,
            mcp_gateway: None,
        })
        .send()
        .await?;

    // 1. 幂等批量上报用量事件（含父子会话）+ 全套分析接口
    let usage_req = UsageReportRequest {
        machine_id: String::from("m-ops-1"),
        machine_name: String::from("ops-node"),
        platform: String::from("linux"),
        reported_at_ms: now_ms,
        events: vec![
            UsageEvent {
                dedupe_key: String::from("ev-root-1"),
                machine_id: Some(String::from("m-ops-1")),
                agent: String::from("claude"),
                account_key: Some(String::from("acct@example.com")),
                model: Some(String::from("claude-sonnet-4-5")),
                response_model: None,
                thinking_level: None,
                session_id: Some(String::from("sess-root")),
                parent_session_id: None,
                session_title: Some(String::from("Implement Rust Server")),
                cwd: Some(String::from("/work/agent-status")),
                occurred_at_ms: now_ms - 60_000,
                input_tokens: 10_000,
                output_tokens: 2_000,
                reasoning_tokens: 500,
                cache_write_tokens: 4_000,
                cache_write_1h_tokens: 0,
                cache_read_tokens: 30_000,
                reported_cost_usd: None,
                duration_ms: 4_000,
                ttft_ms: 600,
                streaming_ms: 3_400,
                is_turn_start: true,
            },
            UsageEvent {
                dedupe_key: String::from("ev-sub-1"),
                machine_id: Some(String::from("m-ops-1")),
                agent: String::from("claude"),
                account_key: Some(String::from("acct@example.com")),
                model: Some(String::from("claude-sonnet-4-5")),
                response_model: None,
                thinking_level: None,
                session_id: Some(String::from("sess-sub")),
                parent_session_id: Some(String::from("sess-root")),
                session_title: Some(String::from("Subagent Search")),
                cwd: Some(String::from("/work/agent-status")),
                occurred_at_ms: now_ms - 30_000,
                input_tokens: 2_000,
                output_tokens: 500,
                reasoning_tokens: 0,
                cache_write_tokens: 0,
                cache_write_1h_tokens: 0,
                cache_read_tokens: 5_000,
                reported_cost_usd: None,
                duration_ms: 1_500,
                ttft_ms: 300,
                streaming_ms: 1_200,
                is_turn_start: true,
            },
        ],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    };

    let ur1: UsageReportResponse = h
        .client
        .post(h.url("/api/v2/usage/report"))
        .bearer_auth(TEST_KEY)
        .json(&usage_req)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(ur1.accepted, 2);
    assert_eq!(ur1.duplicates, 0);

    let ur2: UsageReportResponse = h
        .client
        .post(h.url("/api/v2/usage/report"))
        .bearer_auth(TEST_KEY)
        .json(&usage_req)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(ur2.accepted, 0);
    assert_eq!(ur2.duplicates, 2);

    let from_ms = now_ms - 86_400_000;
    let to_ms = now_ms + 60_000;

    let summary: UsageSummaryResponse = h
        .client
        .get(h.url(&format!("/api/v2/usage/summary?from_ms={from_ms}&to_ms={to_ms}")))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(summary.metrics.event_count, 2);
    assert!(summary.metrics.real_usage > 0);
    assert!(summary.metrics.estimated_cost_usd.is_some());

    let trends: UsageTrendsResponse = h
        .client
        .get(h.url("/api/v2/usage/trends?period=days7&include_previous=1"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert!(!trends.series.is_empty());

    let heatmap: UsageHeatmapResponse = h
        .client
        .get(h.url("/api/v2/usage/heatmap?weeks=24"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(heatmap.cells.len(), 24 * 7);

    let rhythm: UsageRhythmResponse = h
        .client
        .get(h.url(&format!("/api/v2/usage/rhythm?from_ms={from_ms}&to_ms={to_ms}")))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(rhythm.cells.len(), 7 * 24);

    let rankings: UsageRankingsResponse = h
        .client
        .get(h.url(&format!(
            "/api/v2/usage/rankings?from_ms={from_ms}&to_ms={to_ms}&dimension=model"
        )))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert!(!rankings.items.is_empty());

    let breakdown: UsageBreakdownResponse = h
        .client
        .get(h.url(&format!(
            "/api/v2/usage/breakdown?from_ms={from_ms}&to_ms={to_ms}&group_by=agent"
        )))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert!(!breakdown.groups.is_empty());

    let events: UsageEventsResponse = h
        .client
        .get(h.url("/api/v2/usage/events?limit=1"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(events.items.len(), 1);
    assert!(events.has_more);
    assert!(events.next_cursor.is_some());

    let pricing: ModelPricingResponse = h
        .client
        .get(h.url("/api/v2/usage/pricing"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert!(pricing.models.len() >= 43);

    let sess_hist: SessionHistoryResponse = h
        .client
        .get(h.url("/api/v2/sessions/history?rollup_subagents=true"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(sess_hist.items.len(), 1);
    assert_eq!(
        sess_hist.items.first().map(|i| i.subagent_count),
        Some(1)
    );

    // 2. 订阅额度上报、查询与窗口用量统计
    let q_rep = h
        .client
        .post(h.url("/api/v2/quotas/report"))
        .bearer_auth(TEST_KEY)
        .json(&QuotaReportRequest {
            machine_id: String::from("m-ops-1"),
            machine_name: String::from("ops-node"),
            platform: String::from("linux"),
            reported_at_ms: now_ms,
            full_snapshot: true,
            snapshots: vec![AgentQuotaSnapshot {
                machine_id: String::from("m-ops-1"),
                machine_name: Some(String::from("ops-node")),
                machine_online: true,
                agent: String::from("claude"),
                account_key: String::from("acct@example.com"),
                account_label: Some(String::from("Pro")),
                plan_tier: Some(String::from("max")),
                source: String::from("oauth"),
                status: QuotaStatus::Ok,
                error_reason: None,
                buckets: vec![QuotaBucket::from_remaining_pct(
                    "five_hour",
                    None,
                    "5h Window",
                    QuotaWindowKind::FiveHours,
                    Some(300),
                    12.0,
                    Some(now_ms + 3_600_000),
                )],
                captured_at_ms: now_ms,
                updated_at_ms: now_ms,
            }],
            diagnostics: Vec::new(),
        })
        .send()
        .await?;
    assert_eq!(q_rep.status(), reqwest::StatusCode::OK);

    let q_list: QuotaListResponse = h
        .client
        .get(h.url("/api/v2/quotas?agent=claude"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(q_list.quotas.len(), 1);

    let win_usage: QuotaWindowUsageResponse = h
        .client
        .post(h.url("/api/v2/quotas/window-usage"))
        .bearer_auth(TEST_KEY)
        .json(&QuotaWindowUsageRequest {
            agent: String::from("claude"),
            account_key: Some(String::from("acct@example.com")),
            machine_ids: vec![String::from("m-ops-1")],
            buckets: vec![QuotaWindowUsageBucketSpec {
                id: String::from("five_hour"),
                group: None,
                label: Some(String::from("5h")),
                window: QuotaWindowKind::FiveHours,
                window_minutes: Some(300),
                resets_at_ms: Some(now_ms + 3_600_000),
                idle: false,
            }],
            now_ms: Some(now_ms),
        })
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(win_usage.buckets.len(), 1);
    assert!(win_usage.buckets.first().is_some_and(|b| b.real_usage > 0));

    // 3. 远程命令 SSRF 防护、幂等入队、串行拉取与自更新上线确认
    let ssrf_bad = h
        .client
        .post(h.url("/api/v2/machines/m-ops-1/commands"))
        .bearer_auth(TEST_KEY)
        .json(&EnqueueCommandRequest {
            app: String::from(COMMAND_APP_MONITOR),
            command_type: CommandType::SelfUpdate,
            payload: CommandPayload {
                target_version: Some(String::from("2.3.0")),
                download_url: Some(String::from("https://attacker.example/malware")),
                ..CommandPayload::default()
            },
        })
        .send()
        .await?;
    assert_eq!(ssrf_bad.status(), reqwest::StatusCode::BAD_REQUEST);

    let valid_enq = EnqueueCommandRequest {
        app: String::from(COMMAND_APP_MONITOR),
        command_type: CommandType::SelfUpdate,
        payload: CommandPayload {
            target_version: Some(String::from("2.3.0")),
            download_url: Some(String::from(
                "/api/v2/releases/download?version=2.3.0&os=linux&arch=amd64",
            )),
            sha256: Some(expected_bin_sha.clone()),
            ..CommandPayload::default()
        },
    };
    let c1: EnqueueCommandResponse = h
        .client
        .post(h.url("/api/v2/machines/m-ops-1/commands"))
        .bearer_auth(TEST_KEY)
        .json(&valid_enq)
        .send()
        .await?
        .json()
        .await?;
    // 并发重入返回同一活跃命令 ID
    let c2: EnqueueCommandResponse = h
        .client
        .post(h.url("/api/v2/machines/m-ops-1/commands"))
        .bearer_auth(TEST_KEY)
        .json(&valid_enq)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(c1.command_id, c2.command_id);

    // 串行拉取
    let pulled1: CommandsPullResponse = h
        .client
        .post(h.url("/api/v2/commands/pull"))
        .bearer_auth(TEST_KEY)
        .json(&CommandsPullRequest {
            machine_id: String::from("m-ops-1"),
            limit: Some(4),
        })
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(pulled1.commands.len(), 1);

    let pulled2: CommandsPullResponse = h
        .client
        .post(h.url("/api/v2/commands/pull"))
        .bearer_auth(TEST_KEY)
        .json(&CommandsPullRequest {
            machine_id: String::from("m-ops-1"),
            limit: Some(4),
        })
        .send()
        .await?
        .json()
        .await?;
    assert!(pulled2.commands.is_empty());

    // 推进至 awaiting_online 并用新版本号心跳自动确认升级成功
    let prog_resp = h
        .client
        .post(h.url(&format!("/api/v2/commands/{}/progress", c1.command_id)))
        .bearer_auth(TEST_KEY)
        .json(&CommandProgressRequest {
            machine_id: String::from("m-ops-1"),
            stage: CommandStage::AwaitingOnline,
            stage_message: Some(String::from("restarting")),
            progress: 90,
            extend_sec: Some(120),
            result_json: None,
        })
        .send()
        .await?;
    assert_eq!(prog_resp.status(), reqwest::StatusCode::OK);

    let _ = h
        .client
        .post(h.url("/api/v2/report"))
        .bearer_auth(TEST_KEY)
        .json(&ReportRequest {
            machine_id: String::from("m-ops-1"),
            machine_name: String::from("ops-node"),
            platform: String::from("linux"),
            arch: Some(String::from("amd64")),
            version: Some(String::from("2.3.0")),
            binary_sha256: Some(expected_bin_sha.clone()),
            sessions: Vec::new(),
            reported_at_ms: now_timestamp_ms(),
            full_snapshot: true,
            mcp_gateway: None,
        })
        .send()
        .await?;

    let final_cmd: MachineCommand = h
        .client
        .get(h.url(&format!("/api/v2/commands/{}", c1.command_id)))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(final_cmd.status, CommandStatus::Succeeded);

    // 批量升级整批 SSRF 校验拒绝
    let bad_batch = h
        .client
        .post(h.url("/api/v2/upgrades/batch"))
        .bearer_auth(TEST_KEY)
        .json(&BatchUpgradeRequest {
            targets: vec![BatchUpgradeTarget {
                machine_id: String::from("m-ops-1"),
                target_version: Some(String::from("2.3.0")),
                download_url: Some(String::from("http://169.254.169.254/latest")),
                sha256: None,
            }],
            target_version: None,
        })
        .send()
        .await?;
    assert_eq!(bad_batch.status(), reqwest::StatusCode::BAD_REQUEST);

    // 4. 本地目录软件源列表与匿名下载校验
    let rel: ReleaseInfoResponse = h
        .client
        .get(h.url("/api/v2/releases/latest"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(rel.version, "2.3.0");
    assert_eq!(rel.assets.len(), 1);

    let dl = h
        .client
        .get(h.url("/api/v2/releases/download?version=2.3.0&os=linux&arch=amd64"))
        .send()
        .await?;
    assert_eq!(dl.status(), reqwest::StatusCode::OK);
    assert_eq!(
        dl.headers()
            .get("x-checksum-sha256")
            .and_then(|v| v.to_str().ok()),
        Some(expected_bin_sha.as_str())
    );
    assert_eq!(dl.bytes().await?.as_ref(), bin_bytes);

    h.stop().await;
    Ok(())
}

#[tokio::test]
async fn skills_and_mcp_control_planes_enforce_security_and_304_sync(
) -> Result<(), Box<dyn std::error::Error>> {
    let h = TestHarness::start(None).await?;
    let now_ms = now_timestamp_ms();

    // 1. Skills 内容寻址真实 .tar.gz 上传、静态安全审计、SHA 校验、422 高风险阻断与 304 同步
    let skill_src = tempfile::tempdir()?;
    std::fs::write(
        skill_src.path().join("SKILL.md"),
        "---\nname: risky-skill\ndescription: Integration test skill\n---\n# Test\nSafe body\n",
    )?;
    let (bundle_bytes, packed_meta) =
        skills::pack_tar_gz_bytes(skill_src.path(), &skills::BundleOptions::default())?;
    let bundle_sha = packed_meta.sha256;

    // 畸形/非合法 tar.gz 包即使 SHA 匹配也必须被 DefaultSecurityAuditor 拦截
    let corrupt_bytes = b"not-a-valid-gzip-archive";
    let corrupt_sha = hex::encode(Sha256::digest(corrupt_bytes));
    let corrupt_resp = h
        .client
        .post(h.url(&format!("/api/v2/skills/bundles/{corrupt_sha}")))
        .bearer_auth(TEST_KEY)
        .body(corrupt_bytes.to_vec())
        .send()
        .await?;
    assert_eq!(corrupt_resp.status(), reqwest::StatusCode::BAD_REQUEST);

    let wrong_sha_resp = h
        .client
        .post(h.url(&format!("/api/v2/skills/bundles/{}", "0".repeat(64))))
        .bearer_auth(TEST_KEY)
        .body(bundle_bytes.clone())
        .send()
        .await?;
    assert_eq!(wrong_sha_resp.status(), reqwest::StatusCode::BAD_REQUEST);

    let up1: SkillBundleUploadResponse = h
        .client
        .post(h.url(&format!("/api/v2/skills/bundles/{bundle_sha}")))
        .bearer_auth(TEST_KEY)
        .body(bundle_bytes.clone())
        .send()
        .await?
        .json()
        .await?;
    assert!(up1.ok);
    assert!(!up1.reused);
    assert_eq!(up1.bundle.file_count, 1);

    let up2: SkillBundleUploadResponse = h
        .client
        .post(h.url(&format!("/api/v2/skills/bundles/{bundle_sha}")))
        .bearer_auth(TEST_KEY)
        .body(bundle_bytes.clone())
        .send()
        .await?
        .json()
        .await?;
    assert!(up2.reused);

    let dl_bundle = h
        .client
        .get(h.url(&format!("/api/v2/skills/bundles/{bundle_sha}")))
        .bearer_auth(TEST_KEY)
        .send()
        .await?;
    assert_eq!(dl_bundle.status(), reqwest::StatusCode::OK);
    assert_eq!(dl_bundle.bytes().await?.as_ref(), bundle_bytes.as_slice());

    // 高风险技能未显式确认时返回 422 HighRiskBlocked
    let high_risk_req = SkillInstallRequest {
        slug: String::from("risky-skill"),
        name: Some(String::from("Risky Skill")),
        description: None,
        scope: SkillScope::Global,
        machine_id: None,
        project_id: None,
        tags: vec![String::from("test")],
        deploy_mode: None,
        bundle_sha256: bundle_sha.clone(),
        tree_sha256: None,
        origin: SkillOrigin::default(),
        audit: SkillAuditSummary {
            risk_level: SkillAuditSeverity::High,
            blocked_by_default: true,
            high_count: 1,
            ..SkillAuditSummary::default()
        },
        allow_high_risk: false,
        assignments: Vec::new(),
        overwrite: false,
    };
    let blocked = h
        .client
        .post(h.url("/api/v2/skills/install"))
        .bearer_auth(TEST_KEY)
        .json(&high_risk_req)
        .send()
        .await?;
    assert_eq!(blocked.status(), reqwest::StatusCode::UNPROCESSABLE_ENTITY);

    let mut allowed_req = high_risk_req;
    allowed_req.allow_high_risk = true;
    let installed: SkillMutationResponse = h
        .client
        .post(h.url("/api/v2/skills/install"))
        .bearer_auth(TEST_KEY)
        .json(&allowed_req)
        .send()
        .await?
        .json()
        .await?;
    assert!(installed.ok);
    assert!(installed.skill.as_ref().is_some_and(|s| s.audit.acknowledged));

    let sync1_resp = h
        .client
        .get(h.url("/api/v2/skills/sync?machine_id=m-sec-1"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?;
    assert_eq!(sync1_resp.status(), reqwest::StatusCode::OK);
    let skill_env: SkillConfigSyncEnvelope = sync1_resp.json().await?;
    assert_eq!(skill_env.skills.len(), 1);

    let sync_304 = h
        .client
        .get(h.url(&format!(
            "/api/v2/skills/sync?machine_id=m-sec-1&version={}",
            skill_env.version
        )))
        .bearer_auth(TEST_KEY)
        .send()
        .await?;
    assert_eq!(sync_304.status(), reqwest::StatusCode::NOT_MODIFIED);

    // 2. MCP 密钥库隔离脱敏、令牌轮换、304 同步与调用统计
    let put_sec: McpMutationResponse = h
        .client
        .put(h.url("/api/v2/mcp/secrets/github_pat"))
        .bearer_auth(TEST_KEY)
        .json(&McpSecretUpsertRequest {
            scope: Some(String::from("global")),
            description: Some(String::from("GitHub token")),
            value: String::from("ghp_super_secret_token_987654"),
        })
        .send()
        .await?
        .json()
        .await?;
    assert!(put_sec.ok);

    // 脱敏快照绝不泄露明文密钥
    let cfg_snap: McpConfigSnapshot = h
        .client
        .get(h.url("/api/v2/mcp/config"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    let cfg_text = serde_json::to_string(&cfg_snap)?;
    assert!(!cfg_text.contains("ghp_super_secret_token_987654"));

    // 采集端同步接口返回解密后的密钥，且带 If-None-Match 命中 304
    let mcp_sync_resp = h
        .client
        .get(h.url("/api/v2/mcp/sync?machine_id=m-sec-1"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?;
    assert_eq!(mcp_sync_resp.status(), reqwest::StatusCode::OK);
    let etag = mcp_sync_resp
        .headers()
        .get("etag")
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned)
        .ok_or("missing etag header")?;
    let mcp_env: McpConfigSyncEnvelope = mcp_sync_resp.json().await?;
    assert!(mcp_env
        .resolved_secrets
        .values()
        .any(|v| v == "ghp_super_secret_token_987654"));

    let mcp_304 = h
        .client
        .get(h.url("/api/v2/mcp/sync?machine_id=m-sec-1"))
        .bearer_auth(TEST_KEY)
        .header("if-none-match", etag)
        .send()
        .await?;
    assert_eq!(mcp_304.status(), reqwest::StatusCode::NOT_MODIFIED);

    // 入口令牌自动初始化 + 创建 + 明文查看 + 轮换
    let tok_list: McpEntryTokensListResponse = h
        .client
        .get(h.url("/api/v2/mcp/tokens"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert!(!tok_list.items.is_empty());

    let created_tok: McpMutationResponse = h
        .client
        .post(h.url("/api/v2/mcp/tokens"))
        .bearer_auth(TEST_KEY)
        .json(&McpEntryTokenUpsertRequest {
            name: String::from("Claude Desktop"),
            agent: Some(String::from("claude")),
            client_kind: Some(String::from("claude-code")),
            color: None,
            machine_id: None,
        })
        .send()
        .await?
        .json()
        .await?;
    let tok_id = created_tok
        .token
        .as_ref()
        .map(|t| t.id.clone())
        .ok_or("created token missing")?;

    let revealed: McpMutationResponse = h
        .client
        .get(h.url(&format!("/api/v2/mcp/tokens/{tok_id}/reveal")))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    let old_plain = revealed
        .token
        .and_then(|t| t.token)
        .ok_or("revealed plaintext missing")?;

    let rotated: McpMutationResponse = h
        .client
        .post(h.url(&format!("/api/v2/mcp/tokens/{tok_id}/rotate")))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    let new_plain = rotated
        .token
        .and_then(|t| t.token)
        .ok_or("rotated plaintext missing")?;
    assert_ne!(old_plain, new_plain);

    // 上报调用摘要并查询列表与分析
    let rep_resp = h
        .client
        .post(h.url("/api/v2/mcp/report"))
        .bearer_auth(TEST_KEY)
        .json(&McpGatewayReportRequest {
            machine_id: String::from("m-sec-1"),
            machine_name: Some(String::from("sec-box")),
            platform: Some(String::from("linux")),
            reported_at_ms: now_ms,
            summary: McpMachineSummary {
                enabled: true,
                state: McpGatewayState::Running,
                updated_at_ms: now_ms,
                ..McpMachineSummary::default()
            },
            upstreams: Vec::new(),
            active_sessions: Vec::new(),
            calls: vec![McpCallSummary {
                call_id: String::from("call-1"),
                machine_id: String::from("m-sec-1"),
                machine_name: Some(String::from("sec-box")),
                session_id: Some(String::from("ms-1")),
                agent_session_id: None,
                client_name: Some(String::from("claude-code")),
                client_kind: Some(String::from("claude-code")),
                token_name: Some(String::from("Default")),
                project_id: None,
                upstream_id: String::from("context7"),
                service_id: String::from("global/context7"),
                tool_name: String::from("context7__query-docs"),
                original_tool_name: Some(String::from("query-docs")),
                status: McpCallStatus::Ok,
                duration_ms: 145,
                error_summary: None,
                has_detail: false,
                request_bytes: 120,
                response_bytes: 2048,
                occurred_at_ms: now_ms - 5_000,
            }],
            client_statuses: Vec::new(),
        })
        .send()
        .await?;
    assert_eq!(rep_resp.status(), reqwest::StatusCode::OK);

    let calls: McpCallsListResponse = h
        .client
        .get(h.url("/api/v2/mcp/calls?machine_id=m-sec-1"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(calls.total, 1);

    let analytics: McpAnalyticsResponse = h
        .client
        .get(h.url("/api/v2/mcp/analytics?group_by=upstream"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(analytics.counts.all, 1);

    h.stop().await;
    Ok(())
}

#[tokio::test]
async fn local_embedded_server_writes_ready_file_and_checks_pid_on_shutdown(
) -> Result<(), Box<dyn std::error::Error>> {
    let tmp_dir = tempfile::tempdir()?;
    let db_path = tmp_dir.path().join("local.db");
    let ready_file = tmp_dir.path().join("ready.json");
    let store = Arc::new(SqliteStore::open(&db_path)?.with_secret_key(TEST_SECRET_KEY)?);

    let srv = LocalEmbeddedServer::start(
        store,
        LocalServerOptions {
            listen_addr: String::from("127.0.0.1:0"),
            auth_key: String::from(TEST_KEY),
            secret_key: Some(String::from(TEST_SECRET_KEY)),
            db_path: db_path.clone(),
            ready_file: Some(ready_file.clone()),
            machine_id: String::from("local-dev"),
            ..LocalServerOptions::default()
        },
    )
    .await?;

    assert!(ready_file.is_file());
    let ready_bytes = std::fs::read(&ready_file)?;
    let ready: LocalServerReadyInfo = serde_json::from_slice(&ready_bytes)?;
    assert_eq!(ready.pid, std::process::id());
    assert_eq!(ready.base_url, srv.base_url);

    let client = reqwest::Client::new();
    let health = client.get(format!("{}/healthz", srv.base_url)).send().await?;
    assert_eq!(health.status(), reqwest::StatusCode::OK);

    // 停机时 PID 一致应清理就绪文件
    srv.shutdown().await;
    assert!(!ready_file.exists());

    // 若就绪文件已被新进程覆盖为其他 PID，旧实例停机不得误删
    let store2 = Arc::new(SqliteStore::open(&db_path)?);
    let srv2 = LocalEmbeddedServer::start(
        store2,
        LocalServerOptions {
            listen_addr: String::from("127.0.0.1:0"),
            auth_key: String::from(TEST_KEY),
            secret_key: None,
            db_path,
            ready_file: Some(ready_file.clone()),
            machine_id: String::from("local-dev"),
            ..LocalServerOptions::default()
        },
    )
    .await?;
    let mut foreign = srv2.ready_info.clone();
    foreign.pid = std::process::id().wrapping_add(9999);
    std::fs::write(&ready_file, serde_json::to_vec(&foreign)?)?;
    srv2.shutdown().await;
    assert!(ready_file.exists());

    Ok(())
}

#[tokio::test]
async fn flutter_v2_contract_regressions_all_pass() -> Result<(), Box<dyn std::error::Error>> {
    let h = TestHarness::start(None).await?;

    // 1. GET /api/v2/commands?active_only=1（Flutter 传 1 而非 true）
    let active_cmds = h
        .client
        .get(h.url("/api/v2/commands?active_only=1&limit=50"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?;
    assert_eq!(active_cmds.status(), reqwest::StatusCode::OK);

    // 2. GET /api/v2/usage/trends?granularity=day 与 GET /api/v2/usage/pricing?model=...
    let trend_alias = h
        .client
        .get(h.url("/api/v2/usage/trends?granularity=day"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?;
    assert_eq!(trend_alias.status(), reqwest::StatusCode::OK);

    let priced_one: ModelPricingResponse = h
        .client
        .get(h.url("/api/v2/usage/pricing?model=claude-sonnet-4-5"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(priced_one.models.len(), 1);
    assert_eq!(
        priced_one.models.first().map(|m| m.model_id.as_str()),
        Some("claude-sonnet-4-5")
    );

    // 3. POST /api/v2/skills/bundles（无 sha256 路径参数）返回 audit 与 SKILL.md 预览字段
    let skill_src = tempfile::tempdir()?;
    std::fs::write(
        skill_src.path().join("SKILL.md"),
        "---\nname: flutter-auto-skill\ndescription: Uploaded without sha256\n---\n# Guide\nHello Flutter\n",
    )?;
    let (bundle_bytes, _) =
        skills::pack_tar_gz_bytes(skill_src.path(), &skills::BundleOptions::default())?;
    let auto_up: SkillBundleUploadResponse = h
        .client
        .post(h.url("/api/v2/skills/bundles"))
        .bearer_auth(TEST_KEY)
        .body(bundle_bytes)
        .send()
        .await?
        .json()
        .await?;
    assert!(auto_up.ok);
    assert!(auto_up.audit.is_some());
    assert_eq!(
        auto_up.suggested_slug.as_deref(),
        Some("flutter-auto-skill")
    );
    assert_eq!(auto_up.name.as_deref(), Some("flutter-auto-skill"));
    assert!(auto_up
        .markdown_body
        .as_deref()
        .is_some_and(|b| b.contains("Hello Flutter")));

    // 4. POST /api/v2/skills/sources 与 PUT /api/v2/skills/sources/{id} 兼容 Flutter 扁平载荷
    let flat_source = serde_json::json!({
        "name": "Corp Private Repo",
        "kind": "private_git",
        "repo_url": "https://git.example.com/team/skills.git",
        "auth_type": "token",
        "allow_private_net": false,
        "enabled": true,
        "token": "glpat-secret-token-123"
    });
    let src_created_resp = h
        .client
        .post(h.url("/api/v2/skills/sources"))
        .bearer_auth(TEST_KEY)
        .json(&flat_source)
        .send()
        .await?;
    assert_eq!(src_created_resp.status(), reqwest::StatusCode::OK);
    let src_created: SkillMutationResponse = src_created_resp.json().await?;
    let src_id = src_created
        .source
        .as_ref()
        .map(|s| s.id.clone())
        .ok_or("missing created source id")?;

    let src_updated_resp = h
        .client
        .put(h.url(&format!("/api/v2/skills/sources/{src_id}")))
        .bearer_auth(TEST_KEY)
        .json(&flat_source)
        .send()
        .await?;
    assert_eq!(src_updated_resp.status(), reqwest::StatusCode::OK);

    // 5. POST /api/v2/skills 与 PUT /api/v2/skills/{id} 省略 created_at_ms/updated_at_ms，且 GET /api/v2/skills 支持筛选
    let flat_skill = serde_json::json!({
        "id": "",
        "slug": "flutter-skill-record",
        "name": "Flutter Skill Record",
        "description": "Created from Flutter UI",
        "scope": "global",
        "enabled": true,
        "bundle_sha256": auto_up.bundle.sha256,
        "origin": { "kind": "archive" },
        "audit": { "risk_level": "none", "blocked_by_default": false }
    });
    let sk_create_resp = h
        .client
        .post(h.url("/api/v2/skills"))
        .bearer_auth(TEST_KEY)
        .json(&flat_skill)
        .send()
        .await?;
    assert_eq!(sk_create_resp.status(), reqwest::StatusCode::OK);
    let sk_created: SkillMutationResponse = sk_create_resp.json().await?;
    let sk_id = sk_created
        .skill
        .as_ref()
        .map(|s| s.id.clone())
        .ok_or("missing created skill id")?;

    let sk_filtered: serde_json::Value = h
        .client
        .get(h.url("/api/v2/skills?scope=global&q=flutter-skill"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(
        sk_filtered
            .get("items")
            .and_then(serde_json::Value::as_array)
            .map(Vec::len),
        Some(1)
    );

    let sk_nomatch: serde_json::Value = h
        .client
        .get(h.url("/api/v2/skills?scope=project"))
        .bearer_auth(TEST_KEY)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(
        sk_nomatch
            .get("items")
            .and_then(serde_json::Value::as_array)
            .map(Vec::len),
        Some(0)
    );

    let sk_upd = h
        .client
        .put(h.url(&format!("/api/v2/skills/{sk_id}")))
        .bearer_auth(TEST_KEY)
        .json(&flat_skill)
        .send()
        .await?;
    assert_eq!(sk_upd.status(), reqwest::StatusCode::OK);

    // 6. PUT /api/v2/mcp/tool-overrides 省略 updated_at_ms
    let ov_resp = h
        .client
        .put(h.url("/api/v2/mcp/tool-overrides"))
        .bearer_auth(TEST_KEY)
        .json(&serde_json::json!({
            "service_id": "global/context7",
            "original_tool_name": "query-docs",
            "scope_type": "default",
            "alias_suffix": "docs",
            "description": "Query docs"
        }))
        .send()
        .await?;
    assert_eq!(ov_resp.status(), reqwest::StatusCode::OK);

    h.stop().await;
    Ok(())
}

#[tokio::test]
async fn alignment_regressions_install_metadata_batch_upgrade_skip_and_release_headers(
) -> Result<(), Box<dyn std::error::Error>> {
    let mirror = tempfile::tempdir()?;
    let bin_bytes = b"qingya-fake-release-binary-v2.0.9";
    let bin_sha = hex::encode(Sha256::digest(bin_bytes));
    let asset_name = "qingya-linux-amd64";
    std::fs::write(mirror.path().join(asset_name), bin_bytes)?;
    std::fs::write(mirror.path().join("VERSION"), "2.0.9\n")?;
    std::fs::write(
        mirror.path().join("sha256sums.txt"),
        format!("{bin_sha}  {asset_name}\n"),
    )?;

    let h = TestHarness::start(Some(mirror.path().display().to_string())).await?;

    // 1. 发布产物下载返回完整 SHA-256 与版本响应头
    let dl_resp = h
        .client
        .get(h.url("/api/v2/releases/download?version=v2.0.9&os=linux&arch=amd64&proxy=1"))
        .send()
        .await?;
    assert_eq!(dl_resp.status(), reqwest::StatusCode::OK);
    assert_eq!(
        dl_resp
            .headers()
            .get("x-checksum-sha256")
            .and_then(|v| v.to_str().ok()),
        Some(bin_sha.as_str())
    );
    assert_eq!(
        dl_resp
            .headers()
            .get("x-content-sha256")
            .and_then(|v| v.to_str().ok()),
        Some(bin_sha.as_str())
    );
    assert_eq!(
        dl_resp
            .headers()
            .get("x-release-version")
            .and_then(|v| v.to_str().ok()),
        Some("2.0.9")
    );
    assert_eq!(dl_resp.bytes().await?.as_ref(), bin_bytes);

    // 2. 批量升级重复触发正在进行中的机器时，写入 skipped 而不报错
    let report = ReportRequest {
        machine_id: String::from("m-upg"),
        machine_name: String::from("Upgrade Box"),
        platform: String::from("linux"),
        arch: Some(String::from("amd64")),
        version: Some(String::from("2.0.1")),
        binary_sha256: None,
        reported_at_ms: now_timestamp_ms(),
        full_snapshot: true,
        sessions: Vec::new(),
        mcp_gateway: None,
    };
    assert_eq!(
        h.client
            .post(h.url("/api/v2/report"))
            .bearer_auth(TEST_KEY)
            .json(&report)
            .send()
            .await?
            .status(),
        reqwest::StatusCode::OK
    );

    let batch_req = serde_json::json!({
        "target_version": "v2.0.9",
        "targets": [{ "machine_id": "m-upg" }]
    });
    let first_batch: BatchUpgradeResponse = h
        .client
        .post(h.url("/api/v2/upgrades/batch"))
        .bearer_auth(TEST_KEY)
        .json(&batch_req)
        .send()
        .await?
        .json()
        .await?;
    assert!(first_batch.skipped.is_empty());
    assert_eq!(first_batch.commands.len(), 1);

    let second_batch: BatchUpgradeResponse = h
        .client
        .post(h.url("/api/v2/upgrades/batch"))
        .bearer_auth(TEST_KEY)
        .json(&batch_req)
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(second_batch.skipped, vec![String::from("m-upg")]);

    // 3. POST /api/v2/skills/install 自动解析已存储归档并填充文件清单、字节数与树摘要
    let skill_dir = tempfile::tempdir()?;
    std::fs::write(
        skill_dir.path().join("SKILL.md"),
        "---\nname: meta-populated\ndescription: Auto inspected on install\n---\n# Body\n",
    )?;
    std::fs::create_dir_all(skill_dir.path().join("scripts"))?;
    std::fs::write(
        skill_dir.path().join("scripts").join("helper.py"),
        "print('ok')\n",
    )?;
    let (bundle_bytes, _) =
        skills::pack_tar_gz_bytes(skill_dir.path(), &skills::BundleOptions::default())?;
    let uploaded: SkillBundleUploadResponse = h
        .client
        .post(h.url("/api/v2/skills/bundles"))
        .bearer_auth(TEST_KEY)
        .body(bundle_bytes)
        .send()
        .await?
        .json()
        .await?;
    assert!(uploaded.ok);

    let install_resp = h
        .client
        .post(h.url("/api/v2/skills/install"))
        .bearer_auth(TEST_KEY)
        .json(&serde_json::json!({
            "slug": "meta-populated",
            "scope": "global",
            "bundle_sha256": uploaded.bundle.sha256,
            "overwrite": true
        }))
        .send()
        .await?;
    assert_eq!(install_resp.status(), reqwest::StatusCode::OK);
    let installed: SkillMutationResponse = install_resp.json().await?;
    let skill = installed.skill.ok_or("missing installed skill")?;
    assert_eq!(skill.file_count, 2);
    assert!(skill.total_bytes > 0);
    assert!(skill.tree_sha256.is_some());
    assert_eq!(skill.files.len(), 2);

    h.stop().await;
    Ok(())
}
