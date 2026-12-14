use std::collections::{BTreeMap, VecDeque};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use core_types::mcp::{McpCatalogToolItem, McpProxyMode, McpTransport, MCP_DEFAULT_MANAGED_STOP_GRACE_SEC};
use foldhash::{HashMap, HashMapExt};
use futures_util::StreamExt;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Child;
use tokio::sync::{mpsc, oneshot, Mutex as AsyncMutex};
use url::Url;

use crate::effective::ResolvedProxy;
use crate::naming::{canonicalize_json_opt, estimate_tool_tokens};
use crate::redact::Redactor;
use crate::routing::{CatalogPrompt, CatalogResource, CatalogTool, UpstreamCatalog};
use crate::tokens::now_epoch_ms;
use crate::{BoxFuture, McpGatewayError, McpUpstreamClient};

const SERVICE_LOG_RING_CAPACITY: usize = 500;
const STDIO_STDIN_QUEUE_CAPACITY: usize = 64;
const STDIO_MAX_LINE_BYTES: usize = 16 * 1024 * 1024;
const DEFAULT_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const DEFAULT_RPC_TIMEOUT: Duration = Duration::from_secs(30);
pub const MCP_SESSION_ID_HEADER: &str = "Mcp-Session-Id";
const MCP_PROTOCOL_VERSION: &str = "2025-03-26";

#[derive(Debug, Clone)]
pub struct ServiceLogEntry {
    pub at_ms: i64,
    pub stream: String,
    pub line: String,
}

/// 每个上游服务独立的脱敏日志环形缓冲（最多保留 500 行 stderr / 生命周期日志）。
#[derive(Debug, Default)]
pub struct ServiceLogStore {
    inner: Mutex<HashMap<String, VecDeque<ServiceLogEntry>>>,
    redactor: Mutex<Redactor>,
}

impl ServiceLogStore {
    pub fn new(redactor: Redactor) -> Self {
        Self {
            inner: Mutex::new(HashMap::with_capacity(16)),
            redactor: Mutex::new(redactor),
        }
    }

    pub fn update_redactor(&self, redactor: Redactor) {
        if let Ok(mut g) = self.redactor.lock() {
            *g = redactor;
        }
    }

    pub fn push(&self, service_id: &str, stream: &str, raw_line: &str) {
        let trimmed = raw_line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            return;
        }
        let scrubbed = self
            .redactor
            .lock()
            .map(|r| r.redact_error_text(trimmed))
            .unwrap_or_else(|_| trimmed.to_owned());
        if let Ok(mut guard) = self.inner.lock() {
            let ring = guard
                .entry(service_id.to_owned())
                .or_insert_with(|| VecDeque::with_capacity(64));
            if ring.len() >= SERVICE_LOG_RING_CAPACITY {
                let _evicted = ring.pop_front();
            }
            ring.push_back(ServiceLogEntry {
                at_ms: now_epoch_ms(),
                stream: stream.to_owned(),
                line: scrubbed,
            });
        }
    }

    pub fn tail(&self, service_id: &str, limit: usize) -> Vec<ServiceLogEntry> {
        let cap = if limit == 0 {
            100
        } else {
            limit.min(SERVICE_LOG_RING_CAPACITY)
        };
        let Ok(guard) = self.inner.lock() else {
            return Vec::new();
        };
        let Some(ring) = guard.get(service_id) else {
            return Vec::new();
        };
        let skip = ring.len().saturating_sub(cap);
        ring.iter().skip(skip).cloned().collect()
    }
}

/// 严格校验 SSE `event: endpoint` 返回的 POST 地址与初始 SSE 地址同源（scheme + host + port），阻断跨源 SSRF。
pub fn resolve_same_origin_sse_endpoint(
    base: &Url,
    raw_endpoint: &str,
) -> Result<Url, McpGatewayError> {
    let ep = raw_endpoint.trim();
    if ep.is_empty() {
        return Err(McpGatewayError::Upstream(String::from(
            "empty sse endpoint event",
        )));
    }
    let resolved = base
        .join(ep)
        .map_err(|err| McpGatewayError::Upstream(format!("parse sse endpoint {ep:?}: {err}")))?;
    let scheme = resolved.scheme();
    if scheme != "http" && scheme != "https" {
        return Err(McpGatewayError::Upstream(format!(
            "rejected non-http(s) sse endpoint scheme {scheme:?}"
        )));
    }
    let base_origin = canonical_url_origin(base);
    let resolved_origin = canonical_url_origin(&resolved);
    if resolved_origin != base_origin {
        return Err(McpGatewayError::Upstream(format!(
            "rejected cross-origin sse endpoint {resolved} (expected origin {base_origin})"
        )));
    }
    Ok(resolved)
}

pub fn canonical_url_origin(url: &Url) -> String {
    let scheme = url.scheme().to_ascii_lowercase();
    let host = url.host_str().unwrap_or("").to_ascii_lowercase();
    let port = url.port_or_known_default().unwrap_or(0);
    format!("{scheme}://{host}:{port}")
}

pub fn build_http_client(
    proxy: &ResolvedProxy,
    connect_timeout: Duration,
) -> Result<reqwest::Client, McpGatewayError> {
    let timeout = if connect_timeout.is_zero() {
        DEFAULT_CONNECT_TIMEOUT
    } else {
        connect_timeout
    };
    let mut builder = reqwest::Client::builder()
        .connect_timeout(timeout)
        .pool_max_idle_per_host(4)
        .pool_idle_timeout(Duration::from_secs(60));
    match proxy.mode {
        McpProxyMode::Direct => {
            builder = builder.no_proxy();
        }
        McpProxyMode::Custom => {
            if let Some(ref url_str) = proxy.url {
                let mut req_proxy = reqwest::Proxy::all(url_str).map_err(|err| {
                    McpGatewayError::Upstream(format!("invalid proxy url {url_str:?}: {err}"))
                })?;
                if let Some(ref no_p) = proxy.no_proxy {
                    req_proxy = req_proxy.no_proxy(reqwest::NoProxy::from_string(no_p));
                }
                builder = builder.proxy(req_proxy);
            }
        }
        McpProxyMode::System => {}
    }
    builder
        .build()
        .map_err(|err| McpGatewayError::Upstream(format!("build http client: {err}")))
}

/// 合并父进程安全环境变量、代理变量与上游展开密钥，传递给 `stdio` 子进程。
pub fn merge_process_env_with_proxy(
    proxy: &ResolvedProxy,
    overrides: &HashMap<String, String>,
) -> Vec<(String, String)> {
    let mut merged: BTreeMap<String, String> = std::env::vars().collect();
    match proxy.mode {
        McpProxyMode::Direct => {
            for k in [
                "HTTP_PROXY",
                "HTTPS_PROXY",
                "ALL_PROXY",
                "http_proxy",
                "https_proxy",
                "all_proxy",
            ] {
                merged.remove(k);
            }
        }
        McpProxyMode::Custom => {
            if let Some(ref p_url) = proxy.url {
                for k in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] {
                    merged.insert(k.to_owned(), p_url.clone());
                }
            }
            if let Some(ref no_p) = proxy.no_proxy {
                merged.insert(String::from("NO_PROXY"), no_p.clone());
                merged.insert(String::from("no_proxy"), no_p.clone());
            }
        }
        McpProxyMode::System => {
            if let Some(ref no_p) = proxy.no_proxy {
                merged.insert(String::from("NO_PROXY"), no_p.clone());
                merged.insert(String::from("no_proxy"), no_p.clone());
            }
        }
    }
    for (k, v) in overrides {
        merged.insert(k.clone(), v.clone());
    }
    merged.into_iter().collect()
}

/// 上游传输扩展接口（在 `McpUpstreamClient` 基础上提供目录探测、PID 与存活查询）。
pub trait ManagedUpstreamClient: McpUpstreamClient {
    fn pid(&self) -> Option<u32> {
        None
    }
    fn is_closed(&self) -> bool {
        false
    }
    fn fetch_catalog<'a>(
        &'a self,
        service_id: &'a str,
        fingerprint: &'a str,
    ) -> BoxFuture<'a, Result<UpstreamCatalog, McpGatewayError>> {
        Box::pin(async move {
            let items = self.list_tools().await?;
            let tools = items
                .into_iter()
                .map(|item| CatalogTool {
                    name: item.original_name,
                    description: item.description,
                    input_schema: item.input_schema,
                    annotations: None,
                })
                .collect();
            Ok(UpstreamCatalog {
                service_id: service_id.to_owned(),
                fingerprint: fingerprint.to_owned(),
                fetched_at_ms: now_epoch_ms(),
                instructions: None,
                tools,
                resources: Vec::new(),
                prompts: Vec::new(),
            })
        })
    }
    fn read_resource<'a>(
        &'a self,
        _uri: &'a str,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async {
            Err(McpGatewayError::Upstream(String::from(
                "resources/read not supported by upstream client",
            )))
        })
    }
    fn get_prompt<'a>(
        &'a self,
        _name: &'a str,
        _arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async {
            Err(McpGatewayError::Upstream(String::from(
                "prompts/get not supported by upstream client",
            )))
        })
    }
}

fn parse_tools_list_result(res: &serde_json::Value) -> (Vec<CatalogTool>, Vec<McpCatalogToolItem>) {
    let mut catalog = Vec::new();
    let mut items = Vec::new();
    let Some(arr) = res.get("tools").and_then(serde_json::Value::as_array) else {
        return (catalog, items);
    };
    for entry in arr {
        let Some(name) = entry
            .get("name")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let description = entry
            .get("description")
            .and_then(serde_json::Value::as_str)
            .map(str::to_owned);
        let input_schema = entry
            .get("inputSchema")
            .or_else(|| entry.get("input_schema"))
            .map(|v| canonicalize_json_opt(Some(v)));
        let annotations = entry.get("annotations").cloned();
        let tokens = estimate_tool_tokens(
            name,
            description.as_deref().unwrap_or(""),
            input_schema.as_ref(),
        );
        catalog.push(CatalogTool {
            name: name.to_owned(),
            description: description.clone(),
            input_schema: input_schema.clone(),
            annotations,
        });
        items.push(McpCatalogToolItem {
            original_name: name.to_owned(),
            exposed_name: name.to_owned(),
            effective_name: name.to_owned(),
            alias_suffix: None,
            description: description.clone(),
            effective_description: description,
            override_source: core_types::mcp::McpOverrideSource::Upstream,
            alias_source: core_types::mcp::McpOverrideSource::Upstream,
            description_source: core_types::mcp::McpOverrideSource::Upstream,
            estimated_tokens: tokens,
            original_estimated_tokens: tokens,
            input_schema,
            allowed: true,
            project_disabled: false,
        });
    }
    (catalog, items)
}

fn parse_resources_list_result(res: &serde_json::Value) -> Vec<CatalogResource> {
    let Some(arr) = res.get("resources").and_then(serde_json::Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(arr.len());
    for entry in arr {
        let Some(uri) = entry.get("uri").and_then(serde_json::Value::as_str) else {
            continue;
        };
        let name = entry
            .get("name")
            .and_then(serde_json::Value::as_str)
            .unwrap_or(uri);
        out.push(CatalogResource {
            uri: uri.to_owned(),
            name: name.to_owned(),
            description: entry
                .get("description")
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned),
            mime_type: entry
                .get("mimeType")
                .or_else(|| entry.get("mime_type"))
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned),
        });
    }
    out
}

fn parse_prompts_list_result(res: &serde_json::Value) -> Vec<CatalogPrompt> {
    let Some(arr) = res.get("prompts").and_then(serde_json::Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(arr.len());
    for entry in arr {
        let Some(name) = entry.get("name").and_then(serde_json::Value::as_str) else {
            continue;
        };
        let arguments = entry
            .get("arguments")
            .and_then(serde_json::Value::as_array)
            .cloned()
            .unwrap_or_default();
        out.push(CatalogPrompt {
            name: name.to_owned(),
            description: entry
                .get("description")
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned),
            arguments,
        });
    }
    out
}

fn extract_jsonrpc_result(msg: &serde_json::Value) -> Result<serde_json::Value, McpGatewayError> {
    if let Some(err_obj) = msg.get("error") {
        let code = err_obj
            .get("code")
            .and_then(serde_json::Value::as_i64)
            .unwrap_or(-32000);
        let text = err_obj
            .get("message")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("upstream json-rpc error");
        return Err(McpGatewayError::Upstream(format!(
            "json-rpc error ({code}): {text}"
        )));
    }
    Ok(msg
        .get("result")
        .cloned()
        .unwrap_or_else(|| serde_json::json!({})))
}

fn build_initialize_params() -> serde_json::Value {
    serde_json::json!({
        "protocolVersion": MCP_PROTOCOL_VERSION,
        "capabilities": {},
        "clientInfo": {
            "name": "qingya-mcp-gateway",
            "version": "2.0.0"
        }
    })
}

type PendingRpcTable =
    HashMap<u64, oneshot::Sender<Result<serde_json::Value, McpGatewayError>>>;
type PendingRpcMap = Arc<Mutex<PendingRpcTable>>;

fn dispatch_jsonrpc_frame(pending: &Mutex<PendingRpcTable>, raw: &str) {
    let Ok(val) = serde_json::from_str::<serde_json::Value>(raw) else {
        return;
    };
    let id = match val.get("id") {
        Some(serde_json::Value::Number(n)) => n.as_u64(),
        Some(serde_json::Value::String(s)) => s.parse::<u64>().ok(),
        _ => None,
    };
    let Some(req_id) = id else {
        return;
    };
    let tx = pending.lock().ok().and_then(|mut map| map.remove(&req_id));
    if let Some(sender) = tx {
        if let Err(_dropped) = sender.send(extract_jsonrpc_result(&val)) {
            // 调用方超时已释放接收端
        }
    }
}

fn fail_all_pending(pending: &Mutex<PendingRpcTable>, reason: &str) {
    if let Ok(mut map) = pending.lock() {
        for (_, tx) in map.drain() {
            if let Err(_dropped) = tx.send(Err(McpGatewayError::Upstream(reason.to_owned()))) {
                // 调用方已放弃等待
            }
        }
    }
}

// =========================================================================
// 1. Stdio 上游客户端（独立进程组 + stderr 脱敏采集 + 优雅关闭）
// =========================================================================

#[derive(Debug, Clone)]
pub struct StdioClientConfig {
    pub service_id: String,
    pub command: String,
    pub args: Vec<String>,
    pub env: HashMap<String, String>,
    pub cwd: Option<String>,
    pub proxy: ResolvedProxy,
    pub stop_grace: Duration,
    pub rpc_timeout: Duration,
    pub logs: Option<Arc<ServiceLogStore>>,
}

pub struct StdioUpstreamClient {
    service_id: String,
    pid: Option<u32>,
    stop_grace: Duration,
    rpc_timeout: Duration,
    next_id: AtomicU64,
    closed: Arc<AtomicBool>,
    stdin_tx: AsyncMutex<Option<mpsc::Sender<Vec<u8>>>>,
    pending: PendingRpcMap,
    child: AsyncMutex<Option<Child>>,
    instructions: Mutex<Option<String>>,
    logs: Option<Arc<ServiceLogStore>>,
}

impl StdioUpstreamClient {
    pub async fn connect(cfg: StdioClientConfig) -> Result<Self, McpGatewayError> {
        let cmd_str = cfg.command.trim();
        if cmd_str.is_empty() {
            return Err(McpGatewayError::Upstream(String::from(
                "stdio command is empty",
            )));
        }

        let mut std_cmd = std::process::Command::new(cmd_str);
        std_cmd.args(&cfg.args);
        if let Some(ref dir) = cfg.cwd {
            if !dir.trim().is_empty() {
                std_cmd.current_dir(dir);
            }
        }
        std_cmd.env_clear();
        for (k, v) in merge_process_env_with_proxy(&cfg.proxy, &cfg.env) {
            std_cmd.env(k, v);
        }
        std_cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        // 将子进程放入独立进程组（pgid = child_pid），便于停机时完整清理派生子进程且无需 unsafe。
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            std_cmd.process_group(0);
        }

        let mut tokio_cmd = tokio::process::Command::from(std_cmd);
        tokio_cmd.kill_on_drop(true);
        let mut child = tokio_cmd.spawn().map_err(|err| {
            McpGatewayError::Upstream(format!("spawn stdio command {cmd_str:?}: {err}"))
        })?;

        let pid = child.id();
        let Some(mut stdin) = child.stdin.take() else {
            return Err(McpGatewayError::Upstream(String::from(
                "stdio child stdin pipe missing",
            )));
        };
        let Some(stdout) = child.stdout.take() else {
            return Err(McpGatewayError::Upstream(String::from(
                "stdio child stdout pipe missing",
            )));
        };
        let stderr = child.stderr.take();

        if let (Some(ref logs), Some(p)) = (&cfg.logs, pid) {
            logs.push(&cfg.service_id, "lifecycle", &format!("stdio started pid={p}"));
        }

        let (stdin_tx, mut stdin_rx) = mpsc::channel::<Vec<u8>>(STDIO_STDIN_QUEUE_CAPACITY);
        let pending: PendingRpcMap = Arc::new(Mutex::new(HashMap::with_capacity(16)));
        let closed = Arc::new(AtomicBool::new(false));

        // 写协程：顺序将 JSON-RPC 行写入子进程 stdin，关闭通道时立即触发子进程 EOF 退出。
        tokio::spawn(async move {
            while let Some(mut line) = stdin_rx.recv().await {
                if !line.ends_with(b"\n") {
                    line.push(b'\n');
                }
                if stdin.write_all(&line).await.is_err() || stdin.flush().await.is_err() {
                    break;
                }
            }
            if let Err(_err) = stdin.shutdown().await {
                // 管道可能已被对端关闭
            }
        });

        // 读 stdout 协程：按行解析 JSON-RPC 响应并派发到对应调用方。
        let pending_reader = Arc::clone(&pending);
        let closed_reader = Arc::clone(&closed);
        tokio::spawn(async move {
            let mut reader = BufReader::with_capacity(64 * 1024, stdout);
            let mut buf = Vec::with_capacity(4096);
            loop {
                buf.clear();
                match reader.read_until(b'\n', &mut buf).await {
                    Ok(0) => break,
                    Ok(_) => {
                        if buf.len() > STDIO_MAX_LINE_BYTES {
                            continue;
                        }
                        if let Ok(line_str) = std::str::from_utf8(&buf) {
                            let trimmed = line_str.trim();
                            if !trimmed.is_empty() {
                                dispatch_jsonrpc_frame(&pending_reader, trimmed);
                            }
                        }
                    }
                    Err(_) => break,
                }
            }
            closed_reader.store(true, Ordering::Release);
            fail_all_pending(&pending_reader, "stdio upstream stdout closed");
        });

        // 读 stderr 协程：推送至每服务脱敏环形日志缓冲。
        if let Some(stderr_pipe) = stderr {
            let logs_clone = cfg.logs.clone();
            let sid_clone = cfg.service_id.clone();
            tokio::spawn(async move {
                let mut reader = BufReader::with_capacity(32 * 1024, stderr_pipe);
                let mut line = String::with_capacity(256);
                loop {
                    line.clear();
                    match reader.read_line(&mut line).await {
                        Ok(0) | Err(_) => break,
                        Ok(_) => {
                            if let Some(ref logs) = logs_clone {
                                logs.push(&sid_clone, "stderr", &line);
                            }
                        }
                    }
                }
            });
        }

        let stop_grace = if cfg.stop_grace.is_zero() {
            Duration::from_secs(u64::from(MCP_DEFAULT_MANAGED_STOP_GRACE_SEC))
        } else {
            cfg.stop_grace
        };
        let rpc_timeout = if cfg.rpc_timeout.is_zero() {
            DEFAULT_RPC_TIMEOUT
        } else {
            cfg.rpc_timeout
        };

        let client = Self {
            service_id: cfg.service_id,
            pid,
            stop_grace,
            rpc_timeout,
            next_id: AtomicU64::new(1),
            closed,
            stdin_tx: AsyncMutex::new(Some(stdin_tx)),
            pending,
            child: AsyncMutex::new(Some(child)),
            instructions: Mutex::new(None),
            logs: cfg.logs,
        };

        let init_res = client.rpc_call("initialize", build_initialize_params()).await?;
        if let Some(inst) = init_res
            .get("instructions")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if let Ok(mut ig) = client.instructions.lock() {
                *ig = Some(inst.to_owned());
            }
        }
        client.send_notification("notifications/initialized", serde_json::json!({})).await?;
        Ok(client)
    }

    async fn send_notification(
        &self,
        method: &str,
        params: serde_json::Value,
    ) -> Result<(), McpGatewayError> {
        let payload = serde_json::json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        });
        let raw = serde_json::to_vec(&payload)
            .map_err(|err| McpGatewayError::Upstream(format!("encode notification: {err}")))?;
        let tx_opt = self.stdin_tx.lock().await.clone();
        let Some(tx) = tx_opt else {
            return Err(McpGatewayError::Upstream(String::from(
                "stdio transport closed",
            )));
        };
        tx.send(raw)
            .await
            .map_err(|_| McpGatewayError::Upstream(String::from("stdio stdin closed")))
    }

    async fn rpc_call(
        &self,
        method: &str,
        params: serde_json::Value,
    ) -> Result<serde_json::Value, McpGatewayError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(McpGatewayError::Upstream(String::from(
                "stdio transport closed",
            )));
        }
        let id = self.next_id.fetch_add(1, Ordering::AcqRel);
        let (tx, rx) = oneshot::channel();
        if let Ok(mut guard) = self.pending.lock() {
            guard.insert(id, tx);
        }
        let payload = serde_json::json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        });
        let raw = serde_json::to_vec(&payload)
            .map_err(|err| McpGatewayError::Upstream(format!("encode json-rpc request: {err}")))?;

        let stdin_sender = self.stdin_tx.lock().await.clone();
        let Some(stdin_tx) = stdin_sender else {
            if let Ok(mut guard) = self.pending.lock() {
                guard.remove(&id);
            }
            return Err(McpGatewayError::Upstream(String::from(
                "stdio transport closed",
            )));
        };
        if stdin_tx.send(raw).await.is_err() {
            if let Ok(mut guard) = self.pending.lock() {
                guard.remove(&id);
            }
            return Err(McpGatewayError::Upstream(String::from(
                "stdio stdin pipe broken",
            )));
        }

        match tokio::time::timeout(self.rpc_timeout, rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err(McpGatewayError::Upstream(String::from(
                "stdio upstream disconnected while waiting for response",
            ))),
            Err(_) => {
                if let Ok(mut guard) = self.pending.lock() {
                    guard.remove(&id);
                }
                Err(McpGatewayError::Upstream(format!(
                    "stdio rpc timeout calling {method}"
                )))
            }
        }
    }
}

impl McpUpstreamClient for StdioUpstreamClient {
    fn transport(&self) -> McpTransport {
        McpTransport::Stdio
    }

    fn list_tools<'a>(&'a self) -> BoxFuture<'a, Result<Vec<McpCatalogToolItem>, McpGatewayError>> {
        Box::pin(async move {
            let res = self.rpc_call("tools/list", serde_json::json!({})).await?;
            let (_, items) = parse_tools_list_result(&res);
            Ok(items)
        })
    }

    fn call_tool<'a>(
        &'a self,
        tool_name: &'a str,
        arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            let args = if arguments.is_object() {
                arguments
            } else {
                serde_json::json!({})
            };
            self.rpc_call(
                "tools/call",
                serde_json::json!({
                    "name": tool_name,
                    "arguments": args
                }),
            )
            .await
        })
    }

    fn shutdown<'a>(&'a self) -> BoxFuture<'a, Result<(), McpGatewayError>> {
        Box::pin(async move {
            self.closed.store(true, Ordering::Release);
            {
                let mut tx_guard = self.stdin_tx.lock().await;
                let _ = tx_guard.take();
            }
            fail_all_pending(&self.pending, "stdio upstream shut down");

            let mut child_guard = self.child.lock().await;
            if let Some(mut child) = child_guard.take() {
                // 先通过关闭 stdin 等待子进程优雅退出，超时后再按进程组强杀，避免孤儿派生进程滞留。
                let exited = tokio::time::timeout(self.stop_grace, child.wait()).await;
                if exited.is_err() {
                    if let Some(pid) = self.pid {
                        terminate_process_group_best_effort(pid);
                    }
                    if let Err(_kill_err) = child.kill().await {
                        // 子进程可能恰好在强杀前已自行退出
                    }
                    if let Err(_timeout) =
                        tokio::time::timeout(Duration::from_secs(2), child.wait()).await
                    {
                        // 超时不再阻塞关闭流程
                    }
                }
            }
            if let Some(ref logs) = self.logs {
                logs.push(&self.service_id, "lifecycle", "stdio shut down");
            }
            Ok(())
        })
    }
}

impl ManagedUpstreamClient for StdioUpstreamClient {
    fn pid(&self) -> Option<u32> {
        self.pid
    }

    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    fn fetch_catalog<'a>(
        &'a self,
        service_id: &'a str,
        fingerprint: &'a str,
    ) -> BoxFuture<'a, Result<UpstreamCatalog, McpGatewayError>> {
        Box::pin(async move {
            let tools_val = self.rpc_call("tools/list", serde_json::json!({})).await?;
            let (tools, _) = parse_tools_list_result(&tools_val);
            let resources = self
                .rpc_call("resources/list", serde_json::json!({}))
                .await
                .map(|v| parse_resources_list_result(&v))
                .unwrap_or_default();
            let prompts = self
                .rpc_call("prompts/list", serde_json::json!({}))
                .await
                .map(|v| parse_prompts_list_result(&v))
                .unwrap_or_default();
            let instructions = self.instructions.lock().ok().and_then(|g| g.clone());
            Ok(UpstreamCatalog {
                service_id: service_id.to_owned(),
                fingerprint: fingerprint.to_owned(),
                fetched_at_ms: now_epoch_ms(),
                instructions,
                tools,
                resources,
                prompts,
            })
        })
    }

    fn read_resource<'a>(
        &'a self,
        uri: &'a str,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            self.rpc_call("resources/read", serde_json::json!({ "uri": uri }))
                .await
        })
    }

    fn get_prompt<'a>(
        &'a self,
        name: &'a str,
        arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            self.rpc_call(
                "prompts/get",
                serde_json::json!({ "name": name, "arguments": arguments }),
            )
            .await
        })
    }
}

fn terminate_process_group_best_effort(pid: u32) {
    if pid <= 1 {
        return;
    }
    #[cfg(unix)]
    {
        if let Ok(mut child) = std::process::Command::new("kill")
            .args(["-KILL", &format!("-{pid}")])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            if let Err(_wait_err) = child.wait() {
                // 进程组已退出
            }
        }
    }
    #[cfg(windows)]
    {
        if let Ok(mut child) = std::process::Command::new("taskkill")
            .args(["/T", "/F", "/PID", &pid.to_string()])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            if let Err(_wait_err) = child.wait() {
                // 进程树已退出
            }
        }
    }
}

// =========================================================================
// 2. SSE 上游客户端（严格同源 endpoint 校验防 SSRF）
// =========================================================================

#[derive(Debug, Clone)]
pub struct HttpClientConfig {
    pub url: String,
    pub headers: BTreeMap<String, String>,
    pub proxy: ResolvedProxy,
    pub connect_timeout: Duration,
    pub rpc_timeout: Duration,
}

pub struct SseUpstreamClient {
    http: reqwest::Client,
    post_url: Url,
    headers: BTreeMap<String, String>,
    rpc_timeout: Duration,
    next_id: AtomicU64,
    closed: Arc<AtomicBool>,
    pending: PendingRpcMap,
    reader_task: AsyncMutex<Option<tokio::task::JoinHandle<()>>>,
    instructions: Mutex<Option<String>>,
}

impl SseUpstreamClient {
    pub async fn connect(cfg: HttpClientConfig) -> Result<Self, McpGatewayError> {
        let sse_url = Url::parse(cfg.url.trim())
            .map_err(|err| McpGatewayError::Upstream(format!("invalid sse url {:?}: {err}", cfg.url)))?;
        if sse_url.scheme() != "http" && sse_url.scheme() != "https" {
            return Err(McpGatewayError::Upstream(format!(
                "unsupported sse scheme {:?}",
                sse_url.scheme()
            )));
        }
        let connect_timeout = if cfg.connect_timeout.is_zero() {
            DEFAULT_CONNECT_TIMEOUT
        } else {
            cfg.connect_timeout.min(DEFAULT_CONNECT_TIMEOUT)
        };
        let rpc_timeout = if cfg.rpc_timeout.is_zero() {
            DEFAULT_RPC_TIMEOUT
        } else {
            cfg.rpc_timeout
        };
        let http = build_http_client(&cfg.proxy, connect_timeout)?;

        let mut req = http
            .get(sse_url.clone())
            .header("Accept", "text/event-stream")
            .header("Cache-Control", "no-cache");
        for (k, v) in &cfg.headers {
            req = req.header(k.as_str(), v.as_str());
        }
        let resp = tokio::time::timeout(connect_timeout, req.send())
            .await
            .map_err(|_| {
                McpGatewayError::Upstream(format!(
                    "sse connect timeout after {}s",
                    connect_timeout.as_secs()
                ))
            })?
            .map_err(|err| McpGatewayError::Upstream(format!("sse connect failed: {err}")))?;

        if !resp.status().is_success() {
            let status = resp.status();
            let body = resp.text().await.unwrap_or_default();
            return Err(McpGatewayError::Upstream(format!(
                "sse connect status {status}: {}",
                body.trim()
            )));
        }

        let (ep_tx, ep_rx) = oneshot::channel::<Result<Url, McpGatewayError>>();
        let pending: PendingRpcMap = Arc::new(Mutex::new(HashMap::with_capacity(16)));
        let closed = Arc::new(AtomicBool::new(false));

        let pending_reader = Arc::clone(&pending);
        let closed_reader = Arc::clone(&closed);
        let base_url = sse_url.clone();

        let reader_handle = tokio::spawn(async move {
            let mut ep_tx = Some(ep_tx);
            let mut stream = resp.bytes_stream();
            let mut line_buf = String::with_capacity(1024);
            let mut event_name = String::new();
            let mut data_lines: Vec<String> = Vec::new();

            let flush_event = |ev: &mut String,
                               data: &mut Vec<String>,
                               ep_sender: &mut Option<oneshot::Sender<Result<Url, McpGatewayError>>>|
             -> bool {
                if data.is_empty() {
                    ev.clear();
                    return true;
                }
                let payload = data.join("\n");
                data.clear();
                let kind = if ev.is_empty() {
                    "message"
                } else {
                    ev.as_str()
                };
                if kind == "endpoint" {
                    let res = resolve_same_origin_sse_endpoint(&base_url, &payload);
                    let is_ok = res.is_ok();
                    if let Some(tx) = ep_sender.take() {
                        if let Err(_dropped) = tx.send(res) {
                            // 连接等待方已取消
                        }
                    }
                    ev.clear();
                    return is_ok;
                }
                if kind == "message" {
                    dispatch_jsonrpc_frame(&pending_reader, payload.trim());
                }
                ev.clear();
                true
            };

            let mut aborted_ssrf = false;
            while let Some(chunk_res) = stream.next().await {
                let Ok(chunk) = chunk_res else {
                    break;
                };
                let text = String::from_utf8_lossy(&chunk);
                line_buf.push_str(&text);
                while let Some(nl) = line_buf.find('\n') {
                    let raw_line = line_buf
                        .get(..nl)
                        .unwrap_or("")
                        .trim_end_matches('\r')
                        .to_owned();
                    line_buf.drain(..=nl);

                    if raw_line.is_empty() {
                        if !flush_event(&mut event_name, &mut data_lines, &mut ep_tx) {
                            aborted_ssrf = true;
                            break;
                        }
                        continue;
                    }
                    if raw_line.starts_with(':') {
                        continue;
                    }
                    if let Some(ev) = raw_line.strip_prefix("event:") {
                        event_name = ev.trim().to_owned();
                    } else if let Some(d) = raw_line.strip_prefix("data:") {
                        data_lines.push(d.strip_prefix(' ').unwrap_or(d).to_owned());
                    }
                }
                if aborted_ssrf {
                    break;
                }
            }

            if let Some(tx) = ep_tx.take() {
                if let Err(_dropped) = tx.send(Err(McpGatewayError::Upstream(String::from(
                    "sse stream ended before endpoint event",
                )))) {
                    // 等待方已超时
                }
            }
            closed_reader.store(true, Ordering::Release);
            fail_all_pending(&pending_reader, "sse upstream stream closed");
        });

        let post_url = match tokio::time::timeout(connect_timeout, ep_rx).await {
            Ok(Ok(Ok(u))) => u,
            Ok(Ok(Err(err))) => {
                reader_handle.abort();
                return Err(err);
            }
            Ok(Err(_)) => {
                reader_handle.abort();
                return Err(McpGatewayError::Upstream(String::from(
                    "sse endpoint channel closed unexpectedly",
                )));
            }
            Err(_) => {
                reader_handle.abort();
                return Err(McpGatewayError::Upstream(format!(
                    "timeout waiting for sse endpoint event after {}s",
                    connect_timeout.as_secs()
                )));
            }
        };

        let client = Self {
            http,
            post_url,
            headers: cfg.headers,
            rpc_timeout,
            next_id: AtomicU64::new(1),
            closed,
            pending,
            reader_task: AsyncMutex::new(Some(reader_handle)),
            instructions: Mutex::new(None),
        };

        let init_res = client.rpc_call("initialize", build_initialize_params()).await?;
        if let Some(inst) = init_res
            .get("instructions")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if let Ok(mut ig) = client.instructions.lock() {
                *ig = Some(inst.to_owned());
            }
        }
        client
            .send_notification("notifications/initialized", serde_json::json!({}))
            .await?;
        Ok(client)
    }

    async fn post_json(&self, payload: &serde_json::Value) -> Result<(), McpGatewayError> {
        let mut req = self
            .http
            .post(self.post_url.clone())
            .header("Content-Type", "application/json")
            .json(payload);
        for (k, v) in &self.headers {
            req = req.header(k.as_str(), v.as_str());
        }
        let resp = tokio::time::timeout(self.rpc_timeout, req.send())
            .await
            .map_err(|_| McpGatewayError::Upstream(String::from("sse post timeout")))?
            .map_err(|err| McpGatewayError::Upstream(format!("sse post failed: {err}")))?;
        if !resp.status().is_success() {
            let status = resp.status();
            let body = resp.text().await.unwrap_or_default();
            return Err(McpGatewayError::Upstream(format!(
                "sse post status {status}: {}",
                body.trim()
            )));
        }
        Ok(())
    }

    async fn send_notification(
        &self,
        method: &str,
        params: serde_json::Value,
    ) -> Result<(), McpGatewayError> {
        let payload = serde_json::json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        });
        self.post_json(&payload).await
    }

    async fn rpc_call(
        &self,
        method: &str,
        params: serde_json::Value,
    ) -> Result<serde_json::Value, McpGatewayError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(McpGatewayError::Upstream(String::from(
                "sse transport closed",
            )));
        }
        let id = self.next_id.fetch_add(1, Ordering::AcqRel);
        let (tx, rx) = oneshot::channel();
        if let Ok(mut guard) = self.pending.lock() {
            guard.insert(id, tx);
        }
        let payload = serde_json::json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        });
        if let Err(err) = self.post_json(&payload).await {
            if let Ok(mut guard) = self.pending.lock() {
                guard.remove(&id);
            }
            return Err(err);
        }
        match tokio::time::timeout(self.rpc_timeout, rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err(McpGatewayError::Upstream(String::from(
                "sse upstream closed before response",
            ))),
            Err(_) => {
                if let Ok(mut guard) = self.pending.lock() {
                    guard.remove(&id);
                }
                Err(McpGatewayError::Upstream(format!(
                    "sse rpc timeout calling {method}"
                )))
            }
        }
    }
}

impl McpUpstreamClient for SseUpstreamClient {
    fn transport(&self) -> McpTransport {
        McpTransport::Sse
    }

    fn list_tools<'a>(&'a self) -> BoxFuture<'a, Result<Vec<McpCatalogToolItem>, McpGatewayError>> {
        Box::pin(async move {
            let res = self.rpc_call("tools/list", serde_json::json!({})).await?;
            let (_, items) = parse_tools_list_result(&res);
            Ok(items)
        })
    }

    fn call_tool<'a>(
        &'a self,
        tool_name: &'a str,
        arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            let args = if arguments.is_object() {
                arguments
            } else {
                serde_json::json!({})
            };
            self.rpc_call(
                "tools/call",
                serde_json::json!({ "name": tool_name, "arguments": args }),
            )
            .await
        })
    }

    fn shutdown<'a>(&'a self) -> BoxFuture<'a, Result<(), McpGatewayError>> {
        Box::pin(async move {
            self.closed.store(true, Ordering::Release);
            let mut task_guard = self.reader_task.lock().await;
            if let Some(handle) = task_guard.take() {
                handle.abort();
            }
            fail_all_pending(&self.pending, "sse upstream shut down");
            Ok(())
        })
    }
}

impl ManagedUpstreamClient for SseUpstreamClient {
    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    fn fetch_catalog<'a>(
        &'a self,
        service_id: &'a str,
        fingerprint: &'a str,
    ) -> BoxFuture<'a, Result<UpstreamCatalog, McpGatewayError>> {
        Box::pin(async move {
            let tools_val = self.rpc_call("tools/list", serde_json::json!({})).await?;
            let (tools, _) = parse_tools_list_result(&tools_val);
            let resources = self
                .rpc_call("resources/list", serde_json::json!({}))
                .await
                .map(|v| parse_resources_list_result(&v))
                .unwrap_or_default();
            let prompts = self
                .rpc_call("prompts/list", serde_json::json!({}))
                .await
                .map(|v| parse_prompts_list_result(&v))
                .unwrap_or_default();
            let instructions = self.instructions.lock().ok().and_then(|g| g.clone());
            Ok(UpstreamCatalog {
                service_id: service_id.to_owned(),
                fingerprint: fingerprint.to_owned(),
                fetched_at_ms: now_epoch_ms(),
                instructions,
                tools,
                resources,
                prompts,
            })
        })
    }

    fn read_resource<'a>(
        &'a self,
        uri: &'a str,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            self.rpc_call("resources/read", serde_json::json!({ "uri": uri }))
                .await
        })
    }

    fn get_prompt<'a>(
        &'a self,
        name: &'a str,
        arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            self.rpc_call(
                "prompts/get",
                serde_json::json!({ "name": name, "arguments": arguments }),
            )
            .await
        })
    }
}

// =========================================================================
// 3. Streamable HTTP 上游客户端（Mcp-Session-Id 跟踪 + 404 会话过期自动重连一次）
// =========================================================================

pub struct StreamableHttpUpstreamClient {
    http: reqwest::Client,
    endpoint: Url,
    headers: BTreeMap<String, String>,
    rpc_timeout: Duration,
    next_id: AtomicU64,
    closed: AtomicBool,
    session_id: Mutex<Option<String>>,
    reinit_lock: AsyncMutex<()>,
    instructions: Mutex<Option<String>>,
}

enum RawHttpOutcome {
    Result(serde_json::Value),
    Accepted,
    SessionExpired,
}

impl StreamableHttpUpstreamClient {
    pub async fn connect(cfg: HttpClientConfig) -> Result<Self, McpGatewayError> {
        let endpoint = Url::parse(cfg.url.trim()).map_err(|err| {
            McpGatewayError::Upstream(format!("invalid streamable_http url {:?}: {err}", cfg.url))
        })?;
        if endpoint.scheme() != "http" && endpoint.scheme() != "https" {
            return Err(McpGatewayError::Upstream(format!(
                "unsupported streamable_http scheme {:?}",
                endpoint.scheme()
            )));
        }
        let connect_timeout = if cfg.connect_timeout.is_zero() {
            DEFAULT_CONNECT_TIMEOUT
        } else {
            cfg.connect_timeout.min(DEFAULT_CONNECT_TIMEOUT)
        };
        let rpc_timeout = if cfg.rpc_timeout.is_zero() {
            DEFAULT_RPC_TIMEOUT
        } else {
            cfg.rpc_timeout
        };
        let http = build_http_client(&cfg.proxy, connect_timeout)?;

        let client = Self {
            http,
            endpoint,
            headers: cfg.headers,
            rpc_timeout,
            next_id: AtomicU64::new(1),
            closed: AtomicBool::new(false),
            session_id: Mutex::new(None),
            reinit_lock: AsyncMutex::new(()),
            instructions: Mutex::new(None),
        };
        client.initialize_session().await?;
        Ok(client)
    }

    pub fn current_session_id(&self) -> Option<String> {
        self.session_id.lock().ok().and_then(|g| g.clone())
    }

    async fn initialize_session(&self) -> Result<(), McpGatewayError> {
        let _guard = self.reinit_lock.lock().await;
        if let Ok(mut sg) = self.session_id.lock() {
            *sg = None;
        }
        let id = self.next_id.fetch_add(1, Ordering::AcqRel);
        let init_req = serde_json::json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "initialize",
            "params": build_initialize_params(),
        });
        let init_res = match self.send_once(&init_req, Some(id)).await? {
            RawHttpOutcome::Result(v) => v,
            RawHttpOutcome::Accepted => serde_json::json!({}),
            RawHttpOutcome::SessionExpired => {
                return Err(McpGatewayError::Upstream(String::from(
                    "upstream returned 404 during initialize",
                )));
            }
        };
        if let Some(inst) = init_res
            .get("instructions")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if let Ok(mut ig) = self.instructions.lock() {
                *ig = Some(inst.to_owned());
            }
        }
        let notif = serde_json::json!({
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
            "params": {},
        });
        let _ = self.send_once(&notif, None).await?;
        Ok(())
    }

    async fn send_once(
        &self,
        payload: &serde_json::Value,
        expect_id: Option<u64>,
    ) -> Result<RawHttpOutcome, McpGatewayError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(McpGatewayError::Upstream(String::from(
                "streamable_http transport closed",
            )));
        }
        let sid = self.session_id.lock().ok().and_then(|g| g.clone());
        let mut req = self
            .http
            .post(self.endpoint.clone())
            .header("Content-Type", "application/json")
            .header("Accept", "application/json, text/event-stream")
            .json(payload);
        for (k, v) in &self.headers {
            req = req.header(k.as_str(), v.as_str());
        }
        if let Some(ref session_val) = sid {
            req = req.header(MCP_SESSION_ID_HEADER, session_val.as_str());
        }

        let resp = tokio::time::timeout(self.rpc_timeout, req.send())
            .await
            .map_err(|_| McpGatewayError::Upstream(String::from("streamable_http request timeout")))?
            .map_err(|err| McpGatewayError::Upstream(format!("streamable_http send: {err}")))?;

        let status = resp.status();
        // 携带既有 Mcp-Session-Id 收到 HTTP 404 视为上游会话过期，触发透明重握手并重试。
        if status == reqwest::StatusCode::NOT_FOUND && sid.is_some() {
            if let Ok(mut sg) = self.session_id.lock() {
                *sg = None;
            }
            return Ok(RawHttpOutcome::SessionExpired);
        }
        if !status.is_success() {
            let body = resp.text().await.unwrap_or_default();
            return Err(McpGatewayError::Upstream(format!(
                "http mcp status {status}: {}",
                body.trim()
            )));
        }

        if let Some(new_sid) = resp
            .headers()
            .get(MCP_SESSION_ID_HEADER)
            .and_then(|v| v.to_str().ok())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if let Ok(mut sg) = self.session_id.lock() {
                *sg = Some(new_sid.to_owned());
            }
        }

        if status == reqwest::StatusCode::ACCEPTED {
            return Ok(RawHttpOutcome::Accepted);
        }

        let content_type = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_ascii_lowercase();

        let body_text = resp
            .text()
            .await
            .map_err(|err| McpGatewayError::Upstream(format!("read http mcp body: {err}")))?;

        if content_type.starts_with("text/event-stream") {
            let parsed = parse_inline_sse_jsonrpc(&body_text, expect_id)?;
            return Ok(RawHttpOutcome::Result(parsed));
        }

        let trimmed = body_text.trim();
        if trimmed.is_empty() {
            return Ok(RawHttpOutcome::Accepted);
        }
        let val: serde_json::Value = serde_json::from_str(trimmed).map_err(|err| {
            McpGatewayError::Upstream(format!("decode http mcp json response: {err}"))
        })?;
        Ok(RawHttpOutcome::Result(extract_jsonrpc_result(&val)?))
    }

    async fn rpc_call(
        &self,
        method: &str,
        params: serde_json::Value,
    ) -> Result<serde_json::Value, McpGatewayError> {
        let id = self.next_id.fetch_add(1, Ordering::AcqRel);
        let payload = serde_json::json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        });
        match self.send_once(&payload, Some(id)).await? {
            RawHttpOutcome::Result(v) => Ok(v),
            RawHttpOutcome::Accepted => Ok(serde_json::json!({})),
            RawHttpOutcome::SessionExpired => {
                // 会话过期自动重新 initialize 一次并重放原请求
                self.initialize_session().await?;
                let retry_id = self.next_id.fetch_add(1, Ordering::AcqRel);
                let retry_payload = serde_json::json!({
                    "jsonrpc": "2.0",
                    "id": retry_id,
                    "method": method,
                    "params": params
                });
                match self.send_once(&retry_payload, Some(retry_id)).await? {
                    RawHttpOutcome::Result(v) => Ok(v),
                    RawHttpOutcome::Accepted => Ok(serde_json::json!({})),
                    RawHttpOutcome::SessionExpired => Err(McpGatewayError::Upstream(String::from(
                        "upstream mcp session expired repeatedly (404)",
                    ))),
                }
            }
        }
    }
}

fn parse_inline_sse_jsonrpc(
    body: &str,
    expect_id: Option<u64>,
) -> Result<serde_json::Value, McpGatewayError> {
    let mut data_lines: Vec<&str> = Vec::new();
    let mut last_result: Option<serde_json::Value> = None;

    let try_consume = |lines: &mut Vec<&str>,
                       last: &mut Option<serde_json::Value>|
     -> Result<Option<serde_json::Value>, McpGatewayError> {
        if lines.is_empty() {
            return Ok(None);
        }
        let joined = lines.join("\n");
        lines.clear();
        let trimmed = joined.trim();
        if trimmed.is_empty() {
            return Ok(None);
        }
        if let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) {
            let msg_id = match val.get("id") {
                Some(serde_json::Value::Number(n)) => n.as_u64(),
                Some(serde_json::Value::String(s)) => s.parse::<u64>().ok(),
                _ => None,
            };
            if expect_id.is_some() && msg_id == expect_id {
                return Ok(Some(extract_jsonrpc_result(&val)?));
            }
            if val.get("result").is_some() || val.get("error").is_some() {
                *last = Some(extract_jsonrpc_result(&val)?);
            }
        }
        Ok(None)
    };

    for raw_line in body.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.is_empty() {
            if let Some(hit) = try_consume(&mut data_lines, &mut last_result)? {
                return Ok(hit);
            }
            continue;
        }
        if let Some(d) = line.strip_prefix("data:") {
            data_lines.push(d.strip_prefix(' ').unwrap_or(d));
        }
    }
    if let Some(hit) = try_consume(&mut data_lines, &mut last_result)? {
        return Ok(hit);
    }
    Ok(last_result.unwrap_or_else(|| serde_json::json!({})))
}

impl McpUpstreamClient for StreamableHttpUpstreamClient {
    fn transport(&self) -> McpTransport {
        McpTransport::StreamableHttp
    }

    fn list_tools<'a>(&'a self) -> BoxFuture<'a, Result<Vec<McpCatalogToolItem>, McpGatewayError>> {
        Box::pin(async move {
            let res = self.rpc_call("tools/list", serde_json::json!({})).await?;
            let (_, items) = parse_tools_list_result(&res);
            Ok(items)
        })
    }

    fn call_tool<'a>(
        &'a self,
        tool_name: &'a str,
        arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            let args = if arguments.is_object() {
                arguments
            } else {
                serde_json::json!({})
            };
            self.rpc_call(
                "tools/call",
                serde_json::json!({ "name": tool_name, "arguments": args }),
            )
            .await
        })
    }

    fn shutdown<'a>(&'a self) -> BoxFuture<'a, Result<(), McpGatewayError>> {
        Box::pin(async move {
            self.closed.store(true, Ordering::Release);
            let sid = self.session_id.lock().ok().and_then(|mut g| g.take());
            if let Some(session_val) = sid {
                let mut req = self
                    .http
                    .delete(self.endpoint.clone())
                    .header(MCP_SESSION_ID_HEADER, session_val.as_str());
                for (k, v) in &self.headers {
                    req = req.header(k.as_str(), v.as_str());
                }
                if let Err(_err) = tokio::time::timeout(Duration::from_secs(2), req.send()).await {
                    // 上游关闭超时或不可达时直接放行
                }
            }
            Ok(())
        })
    }
}

impl ManagedUpstreamClient for StreamableHttpUpstreamClient {
    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    fn fetch_catalog<'a>(
        &'a self,
        service_id: &'a str,
        fingerprint: &'a str,
    ) -> BoxFuture<'a, Result<UpstreamCatalog, McpGatewayError>> {
        Box::pin(async move {
            let tools_val = self.rpc_call("tools/list", serde_json::json!({})).await?;
            let (tools, _) = parse_tools_list_result(&tools_val);
            let resources = self
                .rpc_call("resources/list", serde_json::json!({}))
                .await
                .map(|v| parse_resources_list_result(&v))
                .unwrap_or_default();
            let prompts = self
                .rpc_call("prompts/list", serde_json::json!({}))
                .await
                .map(|v| parse_prompts_list_result(&v))
                .unwrap_or_default();
            let instructions = self.instructions.lock().ok().and_then(|g| g.clone());
            Ok(UpstreamCatalog {
                service_id: service_id.to_owned(),
                fingerprint: fingerprint.to_owned(),
                fetched_at_ms: now_epoch_ms(),
                instructions,
                tools,
                resources,
                prompts,
            })
        })
    }

    fn read_resource<'a>(
        &'a self,
        uri: &'a str,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            self.rpc_call("resources/read", serde_json::json!({ "uri": uri }))
                .await
        })
    }

    fn get_prompt<'a>(
        &'a self,
        name: &'a str,
        arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>> {
        Box::pin(async move {
            self.rpc_call(
                "prompts/get",
                serde_json::json!({ "name": name, "arguments": arguments }),
            )
            .await
        })
    }
}
