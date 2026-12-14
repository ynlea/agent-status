use serde::{Deserialize, Serialize};
use utoipa::ToSchema;

use crate::common::TimestampMs;

pub const DEFAULT_LOCAL_LISTEN_HOST: &str = "127.0.0.1";
pub const DEFAULT_LOCAL_LISTEN_PORT: u16 = 29135;
pub const DEFAULT_LOCAL_LISTEN_ADDR: &str = "127.0.0.1:29135";
pub const DEFAULT_LOCAL_DB_FILENAME: &str = "qingya-local.db";

/// 桌面内嵌单进程模式（`qingya local`）原子写出的就绪信息文件结构。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct LocalServerReadyInfo {
    pub pid: u32,
    pub base_url: String,
    pub listen_addr: String,
    pub db_path: String,
    pub machine_id: String,
    pub version: String,
    pub started_at_ms: TimestampMs,
    /// 同时保留 RFC3339 字段便于桌面宿主日志与诊断工具直接阅读。
    pub started_at: String,
}
