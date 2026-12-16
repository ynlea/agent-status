//! 轻芽原生多传输 `MCP` 网关契约与完整实现：`stdio` / `sse` / `streamable_http` 连接池、KV-Cache 稳定前缀路由与内置元工具、对端 `PID` 会话关联、三阶段敏感字段脱敏及 16 客户端配置方言读写。

pub mod clients;
pub mod effective;
pub mod memory;
pub mod naming;
pub mod overrides;
pub mod pool;
pub mod prefix_cache;
pub mod proxy;
pub mod redact;
pub mod routing;
pub mod server;
pub mod session_linker;
pub mod tokens;
pub mod transport;

use std::future::Future;
use std::pin::Pin;

use core_types::mcp::{
    McpCatalogToolItem, McpClientApplyResult, McpClientDeleteSnapshotsResult,
    McpClientPreviewResult, McpClientScanResult, McpClientSnapshot, McpClientSnapshotContent,
    McpConfigSyncEnvelope, McpMachineSummary, McpTransport,
};
use thiserror::Error;

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

#[derive(Debug, Error)]
pub enum McpGatewayError {
    #[error("网关仅允许绑定本机回环地址: {0}")]
    NonLoopbackAddress(String),

    #[error("上游 MCP 服务连接或协议交互失败: {0}")]
    Upstream(String),

    #[error("未找到对应的工具或项目路由: {0}")]
    RouteNotFound(String),

    #[error("客户端配置文件解析或写入失败: {0}")]
    ClientConfig(String),

    #[error("快照校验摘要不匹配 (CAS 保护拦截): {0}")]
    SnapshotCasMismatch(String),

    #[error("I/O 错误: {0}")]
    Io(#[from] std::io::Error),

    #[error("底层系统原语错误: {0}")]
    Sys(#[from] sys::error::SysError),
}

/// 单种上游传输协议客户端抽象（`stdio` / `streamable_http` / `sse`）。
pub trait McpUpstreamClient: Send + Sync {
    fn transport(&self) -> McpTransport;
    fn list_tools<'a>(&'a self) -> BoxFuture<'a, Result<Vec<McpCatalogToolItem>, McpGatewayError>>;
    fn call_tool<'a>(
        &'a self,
        tool_name: &'a str,
        arguments: serde_json::Value,
    ) -> BoxFuture<'a, Result<serde_json::Value, McpGatewayError>>;
    fn shutdown<'a>(&'a self) -> BoxFuture<'a, Result<(), McpGatewayError>>;
}

/// 16 个预设编码客户端配置文件方言（`JSON` / `JSONC` / `TOML`）扫描、预览、写入与快照回滚接口。
pub trait McpClientDialectManager: Send + Sync {
    fn scan_clients(
        &self,
        include_candidates: bool,
    ) -> Result<McpClientScanResult, McpGatewayError>;
    fn preview_client(
        &self,
        client_id: &str,
        target_path: Option<&str>,
        server_key: &str,
    ) -> Result<McpClientPreviewResult, McpGatewayError>;
    fn apply_client(
        &self,
        client_id: &str,
        target_path: Option<&str>,
        server_key: &str,
        archive_old: bool,
    ) -> Result<McpClientApplyResult, McpGatewayError>;
    fn list_snapshots(
        &self,
        client_id: Option<&str>,
    ) -> Result<Vec<McpClientSnapshot>, McpGatewayError>;
    fn get_snapshot(
        &self,
        snapshot_id: &str,
    ) -> Result<McpClientSnapshotContent, McpGatewayError>;
    fn restore_snapshot(
        &self,
        snapshot_id: &str,
        expected_sha256: Option<&str>,
    ) -> Result<(), McpGatewayError>;
    fn delete_snapshots(
        &self,
        snapshot_id: Option<&str>,
        client_id: Option<&str>,
        keep_latest: Option<usize>,
    ) -> Result<McpClientDeleteSnapshotsResult, McpGatewayError>;
    fn unapply_client(
        &self,
        client_id: &str,
        target_path: Option<&str>,
        server_key: &str,
    ) -> Result<McpClientApplyResult, McpGatewayError>;
}

/// 单机常驻本地 `MCP` 网关运行时控制接口。
pub trait McpGatewayController: Send + Sync {
    fn machine_summary(&self) -> McpMachineSummary;
    fn apply_sync_envelope<'a>(
        &'a self,
        envelope: McpConfigSyncEnvelope,
    ) -> BoxFuture<'a, Result<(), McpGatewayError>>;
    fn set_live_watch(&self, active: bool);
    fn sleep_all<'a>(
        &'a self,
        include_always_on: bool,
    ) -> BoxFuture<'a, Result<usize, McpGatewayError>>;
    fn shutdown<'a>(&'a self) -> BoxFuture<'a, Result<(), McpGatewayError>>;
}
