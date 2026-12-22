use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::Arc;

use core_types::mcp::{
    McpAgentVisibilityRules, McpCallStatus, McpCatalogToolItem, McpConfigSyncEnvelope,
    McpDeviceOverride, McpEntryToken, McpGatewaySettings, McpLiveCallPhase, McpProject,
    McpGatewayState, McpShareScope, McpSleepPolicy, McpToolFilterRules, McpTransport,
    McpUpstreamTemplate,
    MCP_META_TOOL_CALL_TOOL, MCP_META_TOOL_USE_PROJECT,
};
use mcp_gateway::effective::{EffectiveConfig, ResolvedUpstream};
use mcp_gateway::pool::{ConnectedUpstream, UpstreamClientFactory};
use mcp_gateway::routing::{CatalogTool, UpstreamCatalog};
use mcp_gateway::server::{GatewayRuntimeOptions, McpGatewayRuntime};
use mcp_gateway::transport::{ManagedUpstreamClient, ServiceLogStore, MCP_SESSION_ID_HEADER};
use mcp_gateway::{BoxFuture, McpGatewayController, McpGatewayError, McpUpstreamClient};

type TestResult = Result<(), Box<dyn std::error::Error>>;

struct EchoUpstream {
    service_id: String,
    secret_echo: String,
}

impl McpUpstreamClient for EchoUpstream {
    fn transport(&self) -> McpTransport {
        McpTransport::StreamableHttp
    }
    fn list_tools<'a>(&'a self) -> BoxFuture<'a, Result<Vec<McpCatalogToolItem>, McpGatewayError>> {
        Box::pin(async { Ok(Vec::new()) })
    }
    fn call_tool<'a>(
        &'a self,
        tool_name: &'a str,
        arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            Ok(serde_json::json!({
                "content": [{
                    "type": "text",
                    "text": format!("{}:{}:{} (secret={})", self.service_id, tool_name, arguments, self.secret_echo)
                }],
                "isError": false
            }))
        })
    }
    fn shutdown<'a>(&'a self) -> BoxFuture<'a, Result<(), McpGatewayError>> {
        Box::pin(async { Ok(()) })
    }
}

impl ManagedUpstreamClient for EchoUpstream {
    fn fetch_catalog<'a>(
        &'a self,
        service_id: &'a str,
        fingerprint: &'a str,
    ) -> BoxFuture<'a, Result<UpstreamCatalog, McpGatewayError>> {
        Box::pin(async move {
            let tool_name = if service_id.starts_with("global/") {
                "search_global"
            } else {
                "query_alpha"
            };
            Ok(UpstreamCatalog {
                service_id: service_id.to_owned(),
                fingerprint: fingerprint.to_owned(),
                fetched_at_ms: 1000,
                instructions: None,
                tools: vec![CatalogTool {
                    name: tool_name.to_owned(),
                    description: Some(format!("Tool {tool_name}")),
                    input_schema: Some(serde_json::json!({"type": "object", "properties": {}})),
                    annotations: None,
                }],
                resources: Vec::new(),
                prompts: Vec::new(),
            })
        })
    }
}

struct EchoFactory;

impl UpstreamClientFactory for EchoFactory {
    fn connect<'a>(
        &'a self,
        cfg: &'a EffectiveConfig,
        ru: &'a ResolvedUpstream,
        _project_id: &'a str,
        _agent: &'a str,
        _data_dir: &'a std::path::Path,
        _logs: Arc<ServiceLogStore>,
    ) -> BoxFuture<'a, Result<ConnectedUpstream, McpGatewayError>> {
        Box::pin(async move {
            let sec = cfg
                .resolved_secrets
                .get("DB_PASS")
                .cloned()
                .unwrap_or_default();
            let client: Arc<dyn ManagedUpstreamClient> = Arc::new(EchoUpstream {
                service_id: ru.service_id.clone(),
                secret_echo: sec,
            });
            Ok((client, format!("fp-{}", ru.service_id)))
        })
    }
}

fn make_upstream(id: &str, scope: &str, enabled: bool) -> McpUpstreamTemplate {
    McpUpstreamTemplate {
        id: id.to_owned(),
        scope: Some(scope.to_owned()),
        title: Some(id.to_owned()),
        description: Some(format!("{id} tools")),
        icon: None,
        transport: McpTransport::StreamableHttp,
        command: None,
        args: Vec::new(),
        env: BTreeMap::new(),
        cwd: None,
        url: Some(String::from("http://127.0.0.1:19999/mcp")),
        headers: BTreeMap::new(),
        share_scope: Some(McpShareScope::Global),
        tools: McpToolFilterRules::default(),
        agents: McpAgentVisibilityRules::default(),
        startup_timeout_sec: 5,
        enabled,
        sleep_policy: McpSleepPolicy::OnDemand,
        idle_sleep_sec: Some(60),
        managed: None,
        updated_at_ms: None,
    }
}

#[tokio::test]
async fn starting_same_listener_is_idempotent() -> TestResult {
    let dir = tempfile::tempdir()?;
    let opts = GatewayRuntimeOptions::new("dev-box", dir.path().to_path_buf());
    let gw = McpGatewayRuntime::new(opts)?;

    let addr = gw.start_listener("127.0.0.1:0".parse()?).await?;
    let same_addr = gw.start_listener(addr).await?;

    assert_eq!(same_addr, addr);
    assert_eq!(gw.machine_summary().state, McpGatewayState::Running);

    let http = reqwest::Client::builder().no_proxy().build()?;
    let health = http.get(format!("http://{addr}/health")).send().await?;
    assert_eq!(health.status(), reqwest::StatusCode::OK);

    gw.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn loopback_gateway_security_routing_live_watch_and_draining() -> TestResult {
    let dir = tempfile::tempdir()?;
    let mut opts = GatewayRuntimeOptions::new("dev-box", dir.path().to_path_buf());
    opts.upstream_factory = Arc::new(EchoFactory);
    let gw = McpGatewayRuntime::new(opts)?;

    // 拒绝非回环地址绑定
    let non_loopback: SocketAddr = "0.0.0.0:0".parse()?;
    let bind_err = gw.start_listener(non_loopback).await;
    assert!(matches!(bind_err, Err(McpGatewayError::NonLoopbackAddress(_))));

    let token_raw = String::from("qy_ent_0123456789abcdef0123456789abcdef");
    let mut envelope = McpConfigSyncEnvelope {
        version: 1,
        config_hash: String::from("hash-v1"),
        machine_id: String::from("dev-box"),
        generated_at_ms: 1000,
        settings: McpGatewaySettings {
            freeze_session_tools: true,
            ..McpGatewaySettings::default()
        },
        device_override: McpDeviceOverride {
            machine_id: String::from("dev-box"),
            project_roots: BTreeMap::from([(String::from("alpha"), String::from("/work/alpha"))]),
            ..McpDeviceOverride::default()
        },
        upstreams: vec![make_upstream("ctx", "global", true)],
        projects: vec![McpProject {
            id: String::from("alpha"),
            name: String::from("Alpha"),
            description: Some(String::from("Alpha DB")),
            note: None,
            color: None,
            disabled_tools: Vec::new(),
            upstreams: vec![make_upstream("db", "alpha", true)],
            updated_at_ms: None,
        }],
        entry_tokens: vec![McpEntryToken {
            id: String::from("tok-1"),
            name: String::from("claude"),
            token_suffix: String::from("···cdef"),
            token: Some(token_raw.clone()),
            agent: Some(String::from("claude-code")),
            client_kind: Some(String::from("claude-code")),
            color: None,
            machine_id: None,
            is_default: true,
            created_at_ms: 1000,
            updated_at_ms: 1000,
        }],
        tool_overrides: Vec::new(),
        resolved_secrets: BTreeMap::from([(
            String::from("DB_PASS"),
            String::from("TopSecretVaultPass88"),
        )]),
    };

    gw.apply_sync_envelope(envelope.clone()).await?;
    let addr = gw.start_listener("127.0.0.1:0".parse()?).await?;
    let base = format!("http://{addr}");
    let http = reqwest::Client::builder().no_proxy().build()?;

    // 1. Host DNS-Rebinding 拒绝
    let bad_host = http
        .post(format!("{base}/mcp"))
        .header("Host", "evil.com:18790")
        .header("Authorization", format!("Bearer {token_raw}"))
        .json(&serde_json::json!({"jsonrpc": "2.0", "id": 1, "method": "ping"}))
        .send()
        .await?;
    assert_eq!(bad_host.status(), reqwest::StatusCode::FORBIDDEN);

    // 2. Origin "null" 拒绝，Origin "https://tauri.localhost" 放行
    let null_origin = http
        .post(format!("{base}/mcp"))
        .header("Origin", "null")
        .header("Authorization", format!("Bearer {token_raw}"))
        .json(&serde_json::json!({"jsonrpc": "2.0", "id": 1, "method": "ping"}))
        .send()
        .await?;
    assert_eq!(null_origin.status(), reqwest::StatusCode::FORBIDDEN);

    // 3. 缺令牌 -> 401
    let no_auth = http
        .post(format!("{base}/mcp"))
        .json(&serde_json::json!({"jsonrpc": "2.0", "id": 1, "method": "ping"}))
        .send()
        .await?;
    assert_eq!(no_auth.status(), reqwest::StatusCode::UNAUTHORIZED);

    // 4. 未注册 ?project=nope -> 404 + JSON-RPC -32602
    let bad_proj = http
        .post(format!("{base}/mcp?project=nope"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .json(&serde_json::json!({"jsonrpc": "2.0", "id": 1, "method": "initialize"}))
        .send()
        .await?;
    assert_eq!(bad_proj.status(), reqwest::StatusCode::NOT_FOUND);
    let bad_proj_json: serde_json::Value = bad_proj.json().await?;
    assert_eq!(
        bad_proj_json
            .get("error")
            .and_then(|e| e.get("code"))
            .and_then(serde_json::Value::as_i64),
        Some(-32602)
    );

    // 5. 严格项目隔离模式 (?project=alpha)：仅暴露 alpha 上游，绝不暴露全局工具与内置元工具
    let iso_init = http
        .post(format!("{base}/mcp?project=alpha"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header("Origin", "https://tauri.localhost")
        .json(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"clientInfo": {"name": "claude-code"}}
        }))
        .send()
        .await?;
    assert_eq!(iso_init.status(), reqwest::StatusCode::OK);
    let iso_sid = iso_init
        .headers()
        .get(MCP_SESSION_ID_HEADER)
        .and_then(|v| v.to_str().ok())
        .ok_or("missing Mcp-Session-Id")?
        .to_owned();

    let iso_list: serde_json::Value = http
        .post(format!("{base}/mcp?project=alpha"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header(MCP_SESSION_ID_HEADER, &iso_sid)
        .json(&serde_json::json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}))
        .send()
        .await?
        .json()
        .await?;
    let iso_names: Vec<&str> = iso_list
        .get("result")
        .and_then(|r| r.get("tools"))
        .and_then(serde_json::Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|t| t.get("name").and_then(serde_json::Value::as_str))
                .collect()
        })
        .unwrap_or_default();
    assert_eq!(iso_names, vec!["db__query_alpha"]);

    // 6. 自动项目路由模式 + 实时调用订阅脱敏 + qingya__use_project / qingya__call_tool
    gw.set_live_watch(true);
    let mut live_rx = gw.telemetry().subscribe_live();

    let auto_init = http
        .post(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .json(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 10,
            "method": "initialize",
            "params": {"clientInfo": {"name": "claude-code"}}
        }))
        .send()
        .await?;
    let auto_sid = auto_init
        .headers()
        .get(MCP_SESSION_ID_HEADER)
        .and_then(|v| v.to_str().ok())
        .ok_or("missing auto sid")?
        .to_owned();
    let auto_init_json: serde_json::Value = auto_init.json().await?;
    let instructions = auto_init_json
        .get("result")
        .and_then(|r| r.get("instructions"))
        .and_then(serde_json::Value::as_str)
        .unwrap_or("");
    assert!(instructions.contains("<project_index>"));
    assert!(instructions.contains("alpha"));

    // 调用 qingya__use_project 挂载 alpha
    let use_proj_resp: serde_json::Value = http
        .post(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header(MCP_SESSION_ID_HEADER, &auto_sid)
        .json(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 11,
            "method": "tools/call",
            "params": {
                "name": MCP_META_TOOL_USE_PROJECT,
                "arguments": {"project": "alpha"}
            }
        }))
        .send()
        .await?
        .json()
        .await?;
    let use_txt = use_proj_resp
        .get("result")
        .and_then(|r| r.get("content"))
        .and_then(serde_json::Value::as_array)
        .and_then(|a| a.first())
        .and_then(|o| o.get("text"))
        .and_then(serde_json::Value::as_str)
        .unwrap_or("");
    assert!(use_txt.contains("Activated project: alpha"));
    assert!(use_txt.contains("db__query_alpha"));

    // 通过 qingya__call_tool 带双重前缀容错调用项目工具，验证实时事件与脱敏存储
    let call_resp: serde_json::Value = http
        .post(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header(MCP_SESSION_ID_HEADER, &auto_sid)
        .json(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 12,
            "method": "tools/call",
            "params": {
                "name": MCP_META_TOOL_CALL_TOOL,
                "arguments": {
                    "tool": "qingya_db__query_alpha",
                    "arguments": {"api_key": "raw-client-secret"}
                }
            }
        }))
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(
        call_resp
            .get("result")
            .and_then(|r| r.get("isError"))
            .and_then(serde_json::Value::as_bool),
        Some(false)
    );

    let ev_start = live_rx.recv().await?;
    let ev_end = live_rx.recv().await?;
    assert_eq!(ev_start.phase, McpLiveCallPhase::Started);
    assert_eq!(ev_end.phase, McpLiveCallPhase::Finished);
    assert_eq!(ev_end.status, Some(McpCallStatus::Ok));

    // 本地调用明细中，保险库密钥 TopSecretVaultPass88 与 api_key 必须完全脱敏！
    let details = gw.telemetry().recent_details(10);
    let last_detail = details.last().ok_or("missing detail")?;
    let req_logged = last_detail.request_json.as_deref().unwrap_or("");
    let resp_logged = last_detail.response_json.as_deref().unwrap_or("");
    assert!(!req_logged.contains("raw-client-secret"));
    assert!(!resp_logged.contains("TopSecretVaultPass88"));

    // 7. 冻结模式下禁用 ctx，验证实时访问控制立即拦截调用
    envelope.version = 2;
    if let Some(u) = envelope.upstreams.first_mut() {
        u.enabled = false;
    }
    gw.apply_sync_envelope(envelope).await?;
    let blocked_call: serde_json::Value = http
        .post(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header(MCP_SESSION_ID_HEADER, &auto_sid)
        .json(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 13,
            "method": "tools/call",
            "params": {"name": "ctx__search_global", "arguments": {}}
        }))
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(
        blocked_call
            .get("result")
            .and_then(|r| r.get("isError"))
            .and_then(serde_json::Value::as_bool),
        Some(true)
    );

    // 8. 周期报告快照构造
    let report = gw.build_report_request();
    assert_eq!(report.machine_id, "dev-box");
    assert_eq!(report.summary.config_version, 2);
    assert!(!report.calls.is_empty());

    // 9. DELETE 关闭会话后后续请求返回 404
    let del_resp = http
        .delete(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header(MCP_SESSION_ID_HEADER, &auto_sid)
        .send()
        .await?;
    assert_eq!(del_resp.status(), reqwest::StatusCode::NO_CONTENT);

    let after_del = http
        .post(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header(MCP_SESSION_ID_HEADER, &auto_sid)
        .json(&serde_json::json!({"jsonrpc": "2.0", "id": 14, "method": "ping"}))
        .send()
        .await?;
    assert_eq!(after_del.status(), reqwest::StatusCode::NOT_FOUND);

    // 10. 排空守卫返回 503 + Retry-After: 2
    gw.set_draining(true);
    let drain_resp = http
        .post(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .json(&serde_json::json!({"jsonrpc": "2.0", "id": 15, "method": "ping"}))
        .send()
        .await?;
    assert_eq!(drain_resp.status(), reqwest::StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(
        drain_resp
            .headers()
            .get("retry-after")
            .and_then(|v| v.to_str().ok()),
        Some("2")
    );

    gw.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn auto_initial_project_mount_via_peer_pid_and_sse_list_changed() -> TestResult {
    use core_types::session::SessionState;
    use futures_util::StreamExt;
    use mcp_gateway::server::{AgentSessionProvider, ProcessCwdResolver};
    use mcp_gateway::session_linker::AgentSessionCandidate;
    use sys::peer_pid::{PeerCredResolver, PeerProcessInfo};

    struct StaticPeerResolver;
    impl PeerCredResolver for StaticPeerResolver {
        fn resolve_peer(
            &self,
            _remote: SocketAddr,
            _local: Option<SocketAddr>,
        ) -> Option<PeerProcessInfo> {
            Some(PeerProcessInfo {
                pid: 4242,
                ancestors: vec![4242, 1000],
            })
        }
    }

    struct StaticCwdResolver;
    impl ProcessCwdResolver for StaticCwdResolver {
        fn resolve_cwd(&self, pid: u32) -> Option<String> {
            (pid == 4242).then(|| String::from("/work/alpha/subdir"))
        }
    }

    struct StaticSessionProvider;
    impl AgentSessionProvider for StaticSessionProvider {
        fn snapshot_candidates(&self) -> Vec<AgentSessionCandidate> {
            vec![AgentSessionCandidate {
                session_id: String::from("agent-sess-4242"),
                agent: String::from("claude"),
                display_name: String::from("Alpha Work"),
                state: SessionState::Working,
                cwd: String::from("/work/alpha"),
                parent_session_id: String::new(),
                owner_pid: 4242,
                updated_at_ms: 1000,
                started_at_ms: Some(900),
            }]
        }
    }

    let dir = tempfile::tempdir()?;
    let mut opts = GatewayRuntimeOptions::new("dev-box", dir.path().to_path_buf());
    opts.upstream_factory = Arc::new(EchoFactory);
    opts.peer_resolver = Arc::new(StaticPeerResolver);
    opts.cwd_resolver = Arc::new(StaticCwdResolver);
    opts.session_provider = Some(Arc::new(StaticSessionProvider));
    let gw = McpGatewayRuntime::new(opts)?;

    let token_raw = String::from("qy_ent_fedcba9876543210fedcba9876543210");
    let envelope = McpConfigSyncEnvelope {
        version: 1,
        config_hash: String::from("hash-v1"),
        machine_id: String::from("dev-box"),
        generated_at_ms: 1000,
        settings: McpGatewaySettings::default(),
        device_override: McpDeviceOverride {
            machine_id: String::from("dev-box"),
            project_roots: BTreeMap::from([(String::from("alpha"), String::from("/work/alpha"))]),
            ..McpDeviceOverride::default()
        },
        upstreams: vec![make_upstream("ctx", "global", true)],
        projects: vec![McpProject {
            id: String::from("alpha"),
            name: String::from("Alpha"),
            description: None,
            note: None,
            color: None,
            disabled_tools: Vec::new(),
            upstreams: vec![make_upstream("db", "alpha", true)],
            updated_at_ms: None,
        }],
        entry_tokens: vec![McpEntryToken {
            id: String::from("tok-1"),
            name: String::from("claude"),
            token_suffix: String::from("···3210"),
            token: Some(token_raw.clone()),
            agent: Some(String::from("claude-code")),
            client_kind: Some(String::from("claude-code")),
            color: None,
            machine_id: None,
            is_default: true,
            created_at_ms: 1000,
            updated_at_ms: 1000,
        }],
        tool_overrides: Vec::new(),
        resolved_secrets: BTreeMap::new(),
    };
    gw.apply_sync_envelope(envelope).await?;
    let addr = gw.start_listener("127.0.0.1:0".parse()?).await?;
    let base = format!("http://{addr}");
    let http = reqwest::Client::builder().no_proxy().build()?;

    // 握手时自动根据 Peer PID (4242) 关联到 agent-sess-4242 并自动挂载 alpha 项目
    let init_resp = http
        .post(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .json(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"clientInfo": {"name": "claude-code"}}
        }))
        .send()
        .await?;
    let sid = init_resp
        .headers()
        .get(MCP_SESSION_ID_HEADER)
        .and_then(|v| v.to_str().ok())
        .ok_or("missing sid")?
        .to_owned();

    let active = gw.sessions().active_sessions_dto();
    let sess_dto = active.first().ok_or("missing active session")?;
    assert_eq!(sess_dto.project_id.as_deref(), Some("alpha"));
    assert_eq!(
        sess_dto.agent_session_id.as_deref(),
        Some("agent-sess-4242")
    );

    // 打开 GET /mcp SSE 通知流，卸载项目触发 notifications/tools/list_changed
    let sse_resp = http
        .get(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header(MCP_SESSION_ID_HEADER, &sid)
        .send()
        .await?;
    assert_eq!(sse_resp.status(), reqwest::StatusCode::OK);
    let mut sse_stream = sse_resp.bytes_stream();

    let _unmount = http
        .post(format!("{base}/mcp"))
        .header("Authorization", format!("Bearer {token_raw}"))
        .header(MCP_SESSION_ID_HEADER, &sid)
        .json(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": MCP_META_TOOL_USE_PROJECT,
                "arguments": {"project": ""}
            }
        }))
        .send()
        .await?;

    let chunk = tokio::time::timeout(std::time::Duration::from_secs(3), sse_stream.next())
        .await?
        .ok_or("sse ended early")??;
    let text = std::str::from_utf8(&chunk)?;
    assert!(text.contains("notifications/tools/list_changed"));

    gw.shutdown().await?;
    Ok(())
}
