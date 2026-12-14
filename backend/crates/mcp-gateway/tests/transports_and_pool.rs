use std::collections::BTreeMap;
use std::convert::Infallible;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;

use axum::extract::State;
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::sse::Event;
use axum::response::{IntoResponse, Response, Sse};
use axum::routing::{get, post};
use axum::Router;
use core_types::mcp::{
    McpAgentVisibilityRules, McpCatalogToolItem, McpConfigSyncEnvelope, McpDeviceOverride,
    McpGatewaySettings, McpShareScope, McpSleepPolicy, McpToolFilterRules, McpTransport,
    McpUpstreamTemplate,
};
#[cfg(unix)]
use foldhash::{HashMap, HashMapExt};
use futures_util::stream;
use mcp_gateway::effective::{
    resolve_effective_config, resolve_upstream_runtime_fields, runtime_fingerprint,
    service_data_dir, EffectiveConfig, ResolvedProxy, ResolvedUpstream, TemplateExpandContext,
};
#[cfg(unix)]
use mcp_gateway::memory::ProcessMemoryTracker;
use mcp_gateway::pool::{
    ConnectedUpstream, DefaultUpstreamClientFactory, ProbeScheduler, UpstreamClientFactory,
    UpstreamPool,
};
#[cfg(unix)]
use mcp_gateway::redact::Redactor;
use mcp_gateway::routing::{CatalogTool, UpstreamCatalog};
use mcp_gateway::transport::{
    resolve_same_origin_sse_endpoint, HttpClientConfig, ManagedUpstreamClient, ServiceLogStore,
    SseUpstreamClient, StreamableHttpUpstreamClient, MCP_SESSION_ID_HEADER,
};
use mcp_gateway::{BoxFuture, McpGatewayError, McpUpstreamClient};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use url::Url;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn sse_same_origin_endpoint_validator_blocks_ssrf() -> TestResult {
    let base = Url::parse("http://127.0.0.1:8080/sse")?;

    let ok_rel = resolve_same_origin_sse_endpoint(&base, "/messages?sid=1")?;
    assert_eq!(ok_rel.as_str(), "http://127.0.0.1:8080/messages?sid=1");

    let ok_abs = resolve_same_origin_sse_endpoint(&base, "http://127.0.0.1:8080/rpc")?;
    assert_eq!(ok_abs.as_str(), "http://127.0.0.1:8080/rpc");

    // 跨主机（云元数据 SSRF）
    assert!(resolve_same_origin_sse_endpoint(&base, "http://169.254.169.254/latest/meta-data").is_err());
    // 跨端口
    assert!(resolve_same_origin_sse_endpoint(&base, "http://127.0.0.1:9999/messages").is_err());
    // 跨协议
    assert!(resolve_same_origin_sse_endpoint(&base, "https://127.0.0.1:8080/messages").is_err());
    // 非 HTTP 协议
    assert!(resolve_same_origin_sse_endpoint(&base, "file:///etc/passwd").is_err());
    Ok(())
}

#[tokio::test]
async fn sse_client_rejects_cross_origin_endpoint_and_works_on_same_origin() -> TestResult {
    // 1. 恶意 SSE 上游返回跨源 endpoint -> 必须被硬拦截
    let evil_app = Router::new().route(
        "/sse",
        get(|| async {
            let events = stream::iter(vec![Ok::<Event, Infallible>(
                Event::default()
                    .event("endpoint")
                    .data("http://169.254.169.254/steal"),
            )]);
            Sse::new(events)
        }),
    );
    let evil_listener = TcpListener::bind("127.0.0.1:0").await?;
    let evil_addr = evil_listener.local_addr()?;
    let evil_task = tokio::spawn(async move {
        if let Err(_err) = axum::serve(evil_listener, evil_app).await {}
    });

    let ssrf_res = SseUpstreamClient::connect(HttpClientConfig {
        url: format!("http://{evil_addr}/sse"),
        headers: BTreeMap::new(),
        proxy: ResolvedProxy::default(),
        connect_timeout: Duration::from_secs(3),
        rpc_timeout: Duration::from_secs(3),
    })
    .await;
    assert!(ssrf_res.is_err());
    let err_msg = ssrf_res.err().map(|e| e.to_string()).unwrap_or_default();
    assert!(err_msg.contains("cross-origin"));
    evil_task.abort();

    // 2. 正常同源 SSE 上游完整握手 + tools/list + tools/call
    let (tx, rx) = mpsc::channel::<String>(16);
    let rx_slot = Arc::new(tokio::sync::Mutex::new(Some(rx)));
    let tx_shared = Arc::new(tx);

    let ok_app = Router::new()
        .route(
            "/sse",
            get({
                let rx_slot = Arc::clone(&rx_slot);
                move || async move {
                    let taken = rx_slot.lock().await.take();
                    let s = stream::unfold((true, taken), |(send_ep, mut r)| async move {
                        if send_ep {
                            return Some((
                                Ok::<Event, Infallible>(
                                    Event::default().event("endpoint").data("/messages"),
                                ),
                                (false, r),
                            ));
                        }
                        let msg = r.as_mut()?.recv().await?;
                        Some((
                            Ok::<Event, Infallible>(Event::default().event("message").data(msg)),
                            (false, r),
                        ))
                    });
                    Sse::new(s)
                }
            }),
        )
        .route(
            "/messages",
            post({
                let tx_shared = Arc::clone(&tx_shared);
                move |axum::Json(req): axum::Json<serde_json::Value>| async move {
                    let method = req
                        .get("method")
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("");
                    let Some(id) = req.get("id").cloned() else {
                        return StatusCode::ACCEPTED;
                    };
                    let result = match method {
                        "initialize" => serde_json::json!({
                            "protocolVersion": "2025-03-26",
                            "capabilities": {},
                            "serverInfo": {"name": "mock-sse", "version": "1.0"}
                        }),
                        "tools/list" => serde_json::json!({
                            "tools": [{"name": "ping", "description": "Ping tool"}]
                        }),
                        "tools/call" => serde_json::json!({
                            "content": [{"type": "text", "text": "sse-pong"}],
                            "isError": false
                        }),
                        _ => serde_json::json!({}),
                    };
                    let resp = serde_json::json!({"jsonrpc": "2.0", "id": id, "result": result});
                    if let Ok(text) = serde_json::to_string(&resp) {
                        if let Err(_err) = tx_shared.send(text).await {}
                    }
                    StatusCode::ACCEPTED
                }
            }),
        );

    let ok_listener = TcpListener::bind("127.0.0.1:0").await?;
    let ok_addr = ok_listener.local_addr()?;
    let ok_task = tokio::spawn(async move {
        if let Err(_err) = axum::serve(ok_listener, ok_app).await {}
    });

    let client = SseUpstreamClient::connect(HttpClientConfig {
        url: format!("http://{ok_addr}/sse"),
        headers: BTreeMap::new(),
        proxy: ResolvedProxy::default(),
        connect_timeout: Duration::from_secs(3),
        rpc_timeout: Duration::from_secs(3),
    })
    .await?;

    let tools = client.list_tools().await?;
    assert_eq!(tools.len(), 1);
    assert_eq!(tools.first().map(|t| t.original_name.as_str()), Some("ping"));
    let call_res = client.call_tool("ping", serde_json::json!({})).await?;
    let txt = call_res
        .get("content")
        .and_then(|c| c.as_array())
        .and_then(|a| a.first())
        .and_then(|o| o.get("text"))
        .and_then(serde_json::Value::as_str);
    assert_eq!(txt, Some("sse-pong"));
    client.shutdown().await?;
    ok_task.abort();
    Ok(())
}

#[tokio::test]
async fn streamable_http_auto_reconnects_on_404_session_expired() -> TestResult {
    struct MockState {
        init_count: AtomicUsize,
        expired_once: AtomicBool,
    }
    let state = Arc::new(MockState {
        init_count: AtomicUsize::new(0),
        expired_once: AtomicBool::new(false),
    });

    let app = Router::new()
        .route(
            "/mcp",
            post(
                |State(st): State<Arc<MockState>>,
                 headers: HeaderMap,
                 axum::Json(req): axum::Json<serde_json::Value>| async move {
                    let method = req
                        .get("method")
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("");
                    let sid = headers
                        .get(MCP_SESSION_ID_HEADER)
                        .and_then(|v| v.to_str().ok())
                        .unwrap_or("");
                    if method == "initialize" {
                        let n = st.init_count.fetch_add(1, Ordering::AcqRel) + 1;
                        let new_sid = format!("up-sess-{n}");
                        let mut resp: Response = axum::Json(serde_json::json!({
                            "jsonrpc": "2.0",
                            "id": req.get("id").cloned().unwrap_or(serde_json::Value::Null),
                            "result": {"protocolVersion": "2025-03-26", "capabilities": {}}
                        }))
                        .into_response();
                        if let Ok(hv) = HeaderValue::from_str(&new_sid) {
                            resp.headers_mut().insert(MCP_SESSION_ID_HEADER, hv);
                        }
                        return resp;
                    }
                    if method == "notifications/initialized" {
                        return StatusCode::ACCEPTED.into_response();
                    }
                    // 首次使用 up-sess-1 调用 tools/call 模拟上游重启会话过期返回 404
                    if method == "tools/call"
                        && sid == "up-sess-1"
                        && !st.expired_once.swap(true, Ordering::AcqRel)
                    {
                        return (StatusCode::NOT_FOUND, "session expired").into_response();
                    }
                    let id = req.get("id").cloned().unwrap_or(serde_json::Value::Null);
                    // 用内联 SSE 响应验证 text/event-stream 解析路径
                    let rpc = serde_json::json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{"type": "text", "text": format!("ok-via-{sid}")}],
                            "isError": false
                        }
                    });
                    let sse_body = format!("event: message\ndata: {}\n\n", rpc);
                    (
                        StatusCode::OK,
                        [(axum::http::header::CONTENT_TYPE, "text/event-stream")],
                        sse_body,
                    )
                        .into_response()
                },
            ),
        )
        .with_state(Arc::clone(&state));

    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let srv_task = tokio::spawn(async move {
        if let Err(_err) = axum::serve(listener, app).await {}
    });

    let client = StreamableHttpUpstreamClient::connect(HttpClientConfig {
        url: format!("http://{addr}/mcp"),
        headers: BTreeMap::new(),
        proxy: ResolvedProxy::default(),
        connect_timeout: Duration::from_secs(3),
        rpc_timeout: Duration::from_secs(3),
    })
    .await?;
    assert_eq!(client.current_session_id().as_deref(), Some("up-sess-1"));

    let out = client.call_tool("echo", serde_json::json!({})).await?;
    assert_eq!(state.init_count.load(Ordering::Acquire), 2);
    assert_eq!(client.current_session_id().as_deref(), Some("up-sess-2"));
    let txt = out
        .get("content")
        .and_then(|c| c.as_array())
        .and_then(|a| a.first())
        .and_then(|o| o.get("text"))
        .and_then(serde_json::Value::as_str);
    assert_eq!(txt, Some("ok-via-up-sess-2"));

    client.shutdown().await?;
    srv_task.abort();
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn stdio_client_env_secret_stderr_redaction_and_memory_tracker() -> TestResult {
    let script = r#"
echo "boot token=sk-1234567890abcdef secret=$MY_SECRET" >&2
while IFS= read -r line; do
  id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-03-26","capabilities":{},"instructions":"stdio ok"}}\n' "$id"
      ;;
    *'"method":"tools/list"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo_env","description":"Echo"}]}}\n' "$id"
      ;;
    *'"method":"tools/call"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"env=%s"}],"isError":false}}\n' "$id" "$MY_SECRET"
      ;;
  esac
done
"#;

    let logs = Arc::new(ServiceLogStore::new(Redactor::new(vec![String::from(
        "VaultStdioSecret99",
    )])));
    let mut env = HashMap::new();
    env.insert(String::from("MY_SECRET"), String::from("VaultStdioSecret99"));

    let client = mcp_gateway::transport::StdioUpstreamClient::connect(
        mcp_gateway::transport::StdioClientConfig {
            service_id: String::from("global/demo"),
            command: String::from("/bin/sh"),
            args: vec![String::from("-c"), script.to_owned()],
            env,
            cwd: None,
            proxy: ResolvedProxy::default(),
            stop_grace: Duration::from_secs(2),
            rpc_timeout: Duration::from_secs(5),
            logs: Some(Arc::clone(&logs)),
        },
    )
    .await?;

    let pid = client.pid().ok_or("expected child pid")?;
    let tracker = ProcessMemoryTracker::new();
    let (total_mem, per_pid) = tracker.measure_trees(&[pid]);
    assert!(total_mem >= 0);
    assert!(per_pid.contains_key(&pid));

    let tools = client.list_tools().await?;
    assert_eq!(tools.len(), 1);
    let res = client.call_tool("echo_env", serde_json::json!({})).await?;
    let txt = res
        .get("content")
        .and_then(|c| c.as_array())
        .and_then(|a| a.first())
        .and_then(|o| o.get("text"))
        .and_then(serde_json::Value::as_str);
    assert_eq!(txt, Some("env=VaultStdioSecret99"));

    // 验证 stderr 已被脱敏采集（不含明文密钥与 sk- 前缀）
    tokio::time::sleep(Duration::from_millis(50)).await;
    let tail = logs.tail("global/demo", 20);
    let combined: String = tail.iter().map(|e| e.line.as_str()).collect::<Vec<_>>().join("\n");
    assert!(!combined.contains("VaultStdioSecret99"));
    assert!(!combined.contains("sk-1234567890abcdef"));

    client.shutdown().await?;
    assert!(client.is_closed());
    Ok(())
}

struct MockUpstream {
    closed: AtomicBool,
    shutdown_count: Arc<AtomicUsize>,
}

impl McpUpstreamClient for MockUpstream {
    fn transport(&self) -> McpTransport {
        McpTransport::Stdio
    }
    fn list_tools<'a>(&'a self) -> BoxFuture<'a, Result<Vec<McpCatalogToolItem>, McpGatewayError>> {
        Box::pin(async { Ok(Vec::new()) })
    }
    fn call_tool<'a>(
        &'a self,
        _tool_name: &'a str,
        _arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async { Ok(serde_json::json!({"content": [], "isError": false})) })
    }
    fn shutdown<'a>(&'a self) -> BoxFuture<'a, Result<(), McpGatewayError>> {
        Box::pin(async move {
            self.closed.store(true, Ordering::Release);
            self.shutdown_count.fetch_add(1, Ordering::AcqRel);
            Ok(())
        })
    }
}

impl ManagedUpstreamClient for MockUpstream {
    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }
    fn fetch_catalog<'a>(
        &'a self,
        service_id: &'a str,
        fingerprint: &'a str,
    ) -> BoxFuture<'a, Result<UpstreamCatalog, McpGatewayError>> {
        Box::pin(async move {
            Ok(UpstreamCatalog {
                service_id: service_id.to_owned(),
                fingerprint: fingerprint.to_owned(),
                fetched_at_ms: 1000,
                instructions: None,
                tools: vec![CatalogTool {
                    name: String::from("inspect"),
                    description: Some(String::from("Inspect target")),
                    input_schema: None,
                    annotations: None,
                }],
                resources: Vec::new(),
                prompts: Vec::new(),
            })
        })
    }
}

struct MockFactory {
    connect_count: Arc<AtomicUsize>,
    shutdown_count: Arc<AtomicUsize>,
}

impl UpstreamClientFactory for MockFactory {
    fn connect<'a>(
        &'a self,
        cfg: &'a EffectiveConfig,
        ru: &'a ResolvedUpstream,
        project_id: &'a str,
        agent: &'a str,
        data_dir: &'a std::path::Path,
        _logs: Arc<ServiceLogStore>,
    ) -> BoxFuture<'a, Result<ConnectedUpstream, McpGatewayError>> {
        Box::pin(async move {
            self.connect_count.fetch_add(1, Ordering::AcqRel);
            let proj_root = cfg.project_root_for(project_id);
            let svc_dir = service_data_dir(data_dir, &ru.service_id);
            let svc_dir_str = svc_dir.to_string_lossy().into_owned();
            let ctx = TemplateExpandContext {
                secrets: &cfg.resolved_secrets,
                project_id,
                project_root: &proj_root,
                agent,
                service_data_dir: &svc_dir_str,
            };
            let fields = resolve_upstream_runtime_fields(&ru.def, &ctx);
            let fp = runtime_fingerprint(&ru.def, &fields, &cfg.proxy);
            let client: Arc<dyn ManagedUpstreamClient> = Arc::new(MockUpstream {
                closed: AtomicBool::new(false),
                shutdown_count: Arc::clone(&self.shutdown_count),
            });
            Ok((client, fp))
        })
    }
}

#[tokio::test]
async fn probe_scheduler_sleeps_on_demand_immediately_and_blocks_docker() -> TestResult {
    let dir = tempfile::tempdir()?;
    let connect_count = Arc::new(AtomicUsize::new(0));
    let shutdown_count = Arc::new(AtomicUsize::new(0));
    let factory = Arc::new(MockFactory {
        connect_count: Arc::clone(&connect_count),
        shutdown_count: Arc::clone(&shutdown_count),
    });
    let logs = Arc::new(ServiceLogStore::default());
    let pool = Arc::new(UpstreamPool::new(dir.path().to_path_buf(), factory, Arc::clone(&logs)));
    let prober = ProbeScheduler::new(Arc::clone(&pool));

    let make_tpl = |id: &str, sleep: McpSleepPolicy, scope: McpShareScope| McpUpstreamTemplate {
        id: id.to_owned(),
        scope: Some(String::from("global")),
        title: None,
        description: None,
        icon: None,
        transport: McpTransport::Stdio,
        command: Some(String::from("mock")),
        args: Vec::new(),
        env: BTreeMap::new(),
        cwd: None,
        url: None,
        headers: BTreeMap::new(),
        share_scope: Some(scope),
        tools: McpToolFilterRules::default(),
        agents: McpAgentVisibilityRules::default(),
        startup_timeout_sec: 5,
        enabled: true,
        sleep_policy: sleep,
        idle_sleep_sec: Some(60),
        managed: None,
        updated_at_ms: None,
    };

    let env = McpConfigSyncEnvelope {
        version: 1,
        config_hash: String::from("h"),
        machine_id: String::from("m1"),
        generated_at_ms: 1000,
        settings: McpGatewaySettings::default(),
        device_override: McpDeviceOverride::default(),
        upstreams: vec![
            make_tpl("lazy", McpSleepPolicy::OnDemand, McpShareScope::Global),
            make_tpl("warm", McpSleepPolicy::AlwaysOn, McpShareScope::Global),
        ],
        projects: Vec::new(),
        entry_tokens: Vec::new(),
        tool_overrides: Vec::new(),
        resolved_secrets: BTreeMap::new(),
    };
    let cfg = resolve_effective_config(Some(&env), &[]);

    let probed = prober.probe_missing(&cfg).await;
    assert_eq!(probed, 2);
    // on_demand 探测完立即休眠（0 常驻实例），always_on 保持运行（1 常驻实例）
    assert_eq!(pool.running_instance_count("global/lazy"), 0);
    assert_eq!(pool.running_instance_count("global/warm"), 1);
    assert_eq!(shutdown_count.load(Ordering::Acquire), 1);
    assert!(dir.path().join("catalog_cache.json").is_file());

    // 验证 docker 运行时被默认工厂硬拦截
    let mut docker_tpl = make_tpl("bad", McpSleepPolicy::OnDemand, McpShareScope::Global);
    docker_tpl.command = Some(String::from("/usr/bin/docker"));
    let docker_ru = ResolvedUpstream {
        service_id: String::from("global/bad"),
        scope: String::from("global"),
        local_only: false,
        def: docker_tpl,
    };
    let default_factory = DefaultUpstreamClientFactory;
    let docker_res = default_factory
        .connect(&cfg, &docker_ru, "", "test", dir.path(), logs)
        .await;
    assert!(docker_res.is_err());

    Ok(())
}

#[tokio::test]
async fn three_tier_share_scope_pool_and_fingerprint_reconcile() -> TestResult {
    let dir = tempfile::tempdir()?;
    let connect_count = Arc::new(AtomicUsize::new(0));
    let shutdown_count = Arc::new(AtomicUsize::new(0));
    let factory = Arc::new(MockFactory {
        connect_count: Arc::clone(&connect_count),
        shutdown_count: Arc::clone(&shutdown_count),
    });
    let logs = Arc::new(ServiceLogStore::default());
    let pool = UpstreamPool::new(dir.path().to_path_buf(), factory, logs);

    let make_tpl = |id: &str, scope: McpShareScope, arg: &str| McpUpstreamTemplate {
        id: id.to_owned(),
        scope: Some(String::from("global")),
        title: None,
        description: None,
        icon: None,
        transport: McpTransport::Stdio,
        command: Some(String::from("mock")),
        args: vec![arg.to_owned()],
        env: BTreeMap::new(),
        cwd: None,
        url: None,
        headers: BTreeMap::new(),
        share_scope: Some(scope),
        tools: McpToolFilterRules::default(),
        agents: McpAgentVisibilityRules::default(),
        startup_timeout_sec: 5,
        enabled: true,
        sleep_policy: McpSleepPolicy::OnDemand,
        idle_sleep_sec: Some(60),
        managed: None,
        updated_at_ms: None,
    };

    let mut env = McpConfigSyncEnvelope {
        version: 1,
        config_hash: String::from("h1"),
        machine_id: String::from("m1"),
        generated_at_ms: 1000,
        settings: McpGatewaySettings::default(),
        device_override: McpDeviceOverride::default(),
        upstreams: vec![
            make_tpl("g_svc", McpShareScope::Global, "v1"),
            make_tpl("p_svc", McpShareScope::Project, "v1"),
            make_tpl("s_svc", McpShareScope::Session, "v1"),
        ],
        projects: Vec::new(),
        entry_tokens: Vec::new(),
        tool_overrides: Vec::new(),
        resolved_secrets: BTreeMap::new(),
    };
    let cfg = resolve_effective_config(Some(&env), &[]);

    let ru_g = cfg.upstreams.get("global/g_svc").ok_or("missing g_svc")?;
    let ru_p = cfg.upstreams.get("global/p_svc").ok_or("missing p_svc")?;
    let ru_s = cfg.upstreams.get("global/s_svc").ok_or("missing s_svc")?;

    // Global 跨项目跨会话复用 1 个实例
    let g1 = pool.acquire_instance(&cfg, ru_g, "p1", "s1", "claude").await?;
    let g2 = pool.acquire_instance(&cfg, ru_g, "p2", "s2", "codex").await?;
    assert_eq!(g1.key, g2.key);
    assert_eq!(pool.running_instance_count("global/g_svc"), 1);

    // Project 按项目隔离
    let p1 = pool.acquire_instance(&cfg, ru_p, "p1", "s1", "claude").await?;
    let p2 = pool.acquire_instance(&cfg, ru_p, "p2", "s1", "claude").await?;
    assert_ne!(p1.key, p2.key);
    assert_eq!(pool.running_instance_count("global/p_svc"), 2);

    // Session 按会话隔离，且 close_session_instances 仅清理对应会话
    let s1 = pool.acquire_instance(&cfg, ru_s, "p1", "sess-1", "claude").await?;
    let s2 = pool.acquire_instance(&cfg, ru_s, "p1", "sess-2", "claude").await?;
    assert_ne!(s1.key, s2.key);
    assert_eq!(pool.running_instance_count("global/s_svc"), 2);
    assert_eq!(pool.close_session_instances("sess-1").await, 1);
    assert_eq!(pool.running_instance_count("global/s_svc"), 1);

    // 配置变更指纹漂移仅重建漂移服务
    if let Some(u) = env.upstreams.first_mut() {
        u.args = vec![String::from("v2")];
    }
    let cfg_v2 = resolve_effective_config(Some(&env), &[]);
    let evicted = pool.reconcile_config(&cfg_v2).await;
    assert_eq!(evicted, 1);
    assert_eq!(pool.running_instance_count("global/g_svc"), 0);
    assert_eq!(pool.running_instance_count("global/p_svc"), 2);
    assert_eq!(pool.running_instance_count("global/s_svc"), 1);

    Ok(())
}
