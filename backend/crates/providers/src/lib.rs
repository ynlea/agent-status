//! 轻芽采集引擎契约：26 个编码代理状态识别与增量用量解析、15 个渠道订阅额度探测及 `setup` / `doctor` 钩子挂载。

pub mod agents;
pub mod antigravity_pb;
pub mod codex_watcher;
pub mod config;
pub mod context_estimate;
pub mod hook;
pub mod liveness;
pub mod markers;
pub mod orca_wsl;
pub mod otel;
pub mod otel_receiver;
pub mod plugins;
pub mod quota_common;
pub mod quota_sync;
pub mod quotas;
pub mod runner;
pub mod session_store;
pub mod session_sync;
pub mod setup;
pub mod state_engine;
pub mod state_providers;
pub mod statusline;
pub mod summary;
pub mod upgrade;
pub mod usage_common;
pub mod usage_sync;

use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::time::Duration;

use core_types::command::{
    AgentParadigm, DoctorReport, MonitorStatusAgentInfo, MonitorStatusConfigSnapshot,
    MonitorStatusOpResult,
};
use core_types::quota::{AgentQuotaSnapshot, QuotaDiagnostic};
use core_types::session::Session;
use core_types::usage::{SessionContextBreakdown, UsageEvent, UsageTimingPatch};
use thiserror::Error;

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

const _: fn() = || {
    fn assert_linked<T>() {}
    assert_linked::<notify::RecommendedWatcher>();
    assert_linked::<regex::Regex>();
    assert_linked::<ruzstd::decoding::FrameDecoder>();
    assert_linked::<url::Url>();
};

#[derive(Debug, Error)]
pub enum ProviderError {
    #[error("文件系统读取失败 ({path}): {source}")]
    Io {
        path: PathBuf,
        #[source]
        source: std::io::Error,
    },

    #[error("代理本地 SQLite 读取失败: {0}")]
    Sqlite(#[from] rusqlite::Error),

    #[error("JSON 解析错误: {0}")]
    Json(#[from] serde_json::Error),

    #[error("额度接口网络请求失败: {0}")]
    Http(#[from] reqwest::Error),

    #[error("底层系统适配错误: {0}")]
    Sys(#[from] sys::error::SysError),

    #[error("不支持的代理渠道标识: {0}")]
    UnsupportedAgent(String),

    #[error("配置无效或安全校验未通过: {0}")]
    Config(String),

    #[error("压缩数据流解压失败: {0}")]
    Decompress(String),

    #[error("外部命令或探测超时: {0}")]
    Timeout(String),
}

/// 按规范化标识查询 26 个内置代理描述符之一。
pub fn lookup_agent_descriptor(slug: &str) -> Option<&'static AgentDescriptor> {
    let want = slug.trim().to_ascii_lowercase();
    CODING_AGENT_CATALOG.iter().find(|d| d.slug == want)
}

/// 判断代理是否支持子代理状态折叠（严格对齐 `allAgentSpecs`）。
pub fn agent_supports_subagent(slug: &str) -> bool {
    matches!(
        slug.trim().to_ascii_lowercase().as_str(),
        "claude" | "codex" | "copilot" | "antigravity" | "opencode" | "dsh"
    )
}

/// 生成供客户端展示的能力标签列表。
pub fn agent_capabilities(desc: &AgentDescriptor) -> Vec<String> {
    let mut out = Vec::with_capacity(4);
    if desc.supports_hook && desc.paradigm == AgentParadigm::Plugin {
        out.push(String::from("插件事件"));
    } else if desc.supports_hook {
        out.push(String::from("Hook 事件"));
    } else if desc.paradigm == AgentParadigm::StructuredLog {
        out.push(String::from("结构化日志"));
    } else {
        out.push(String::from("只读文件推断"));
    }
    if desc.supports_confirm {
        out.push(String::from("待确认"));
    }
    if desc.supports_done {
        out.push(String::from("完成态"));
    }
    if agent_supports_subagent(desc.slug) {
        out.push(String::from("子代理"));
    }
    out
}

/// 单个编码代理渠道静态元数据定义（与 `allAgentSpecs` 严格一比一对齐）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AgentDescriptor {
    pub slug: &'static str,
    pub display_name: &'static str,
    pub paradigm: AgentParadigm,
    pub supports_hook: bool,
    pub supports_confirm: bool,
    pub supports_done: bool,
    pub supports_quota: bool,
}

/// 全部 26 个编码代理渠道静态注册表（21 个支持钩子/插件接入，15 个支持订阅额度探测）。
pub const CODING_AGENT_CATALOG: [AgentDescriptor; 26] = [
    AgentDescriptor {
        slug: "claude",
        display_name: "Claude Code",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "codex",
        display_name: "Codex",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "antigravity",
        display_name: "Antigravity",
        paradigm: AgentParadigm::SpecialHook,
        supports_hook: true,
        supports_confirm: false,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "gemini",
        display_name: "Gemini CLI",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "copilot",
        display_name: "Copilot CLI",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "opencode",
        display_name: "OpenCode",
        paradigm: AgentParadigm::Plugin,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "pi",
        display_name: "Pi",
        paradigm: AgentParadigm::Plugin,
        supports_hook: true,
        supports_confirm: false,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "omp",
        display_name: "Oh My Pi",
        paradigm: AgentParadigm::Plugin,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "omo",
        display_name: "Oh My OpenCode",
        paradigm: AgentParadigm::Plugin,
        supports_hook: true,
        supports_confirm: false,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "dsh",
        display_name: "DeepSeek Harness",
        paradigm: AgentParadigm::StructuredLog,
        supports_hook: false,
        supports_confirm: true,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "kimi",
        display_name: "Kimi",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "qwen",
        display_name: "Qwen Code",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "openclaw",
        display_name: "OpenClaw",
        paradigm: AgentParadigm::Plugin,
        supports_hook: true,
        supports_confirm: false,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "hermes",
        display_name: "Hermes",
        paradigm: AgentParadigm::Plugin,
        supports_hook: true,
        supports_confirm: false,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "cline",
        display_name: "Cline",
        paradigm: AgentParadigm::StructuredLog,
        supports_hook: false,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "roo",
        display_name: "Roo Code",
        paradigm: AgentParadigm::StructuredLog,
        supports_hook: false,
        supports_confirm: true,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "kilo",
        display_name: "Kilo Code",
        paradigm: AgentParadigm::Plugin,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "amp",
        display_name: "Amp",
        paradigm: AgentParadigm::Plugin,
        supports_hook: true,
        supports_confirm: false,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "droid",
        display_name: "Droid",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "goose",
        display_name: "Goose",
        paradigm: AgentParadigm::SpecialHook,
        supports_hook: true,
        supports_confirm: false,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "zed",
        display_name: "Zed",
        paradigm: AgentParadigm::Passive,
        supports_hook: false,
        supports_confirm: false,
        supports_done: false,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "kiro",
        display_name: "Kiro",
        paradigm: AgentParadigm::SpecialHook,
        supports_hook: true,
        supports_confirm: false,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "grok",
        display_name: "Grok CLI",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "zcode",
        display_name: "ZCode",
        paradigm: AgentParadigm::Passive,
        supports_hook: false,
        supports_confirm: false,
        supports_done: false,
        supports_quota: true,
    },
    AgentDescriptor {
        slug: "codebuddy",
        display_name: "CodeBuddy",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: false,
    },
    AgentDescriptor {
        slug: "workbuddy",
        display_name: "WorkBuddy",
        paradigm: AgentParadigm::Hook,
        supports_hook: true,
        supports_confirm: true,
        supports_done: true,
        supports_quota: false,
    },
];

/// 单文件或单表增量扫描游标快照（含 SQLite WAL 指纹、会话上下文水位与最后已知会话元数据）。
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct UsageScanCursor {
    pub kind: Option<String>,
    pub byte_offset: u64,
    pub mtime_ms: i64,
    pub file_size: u64,
    pub wal_size: u64,
    pub wal_mod_ns: i64,
    pub last_row_id: i64,
    pub watermark: Option<String>,
    pub tail_digest: Option<String>,
    pub last_model: Option<String>,
    pub last_cwd: Option<String>,
    pub last_parent: Option<String>,
    pub context_mod_ns: i64,
    pub context_size: u64,
}

/// 单次增量扫描产出的归一化事件、计时补丁与上下文窗口快照。
#[derive(Debug, Clone, Default)]
pub struct UsageScanBatch {
    pub events: Vec<UsageEvent>,
    pub timing_patches: Vec<UsageTimingPatch>,
    pub context_snapshots: Vec<SessionContextBreakdown>,
}

/// 单个代理渠道的实时会话状态采集接口。
pub trait StateProvider: Send + Sync {
    fn agent_slug(&self) -> &'static str;
    fn collect_sessions(&self, machine_id: &str) -> Result<Vec<Session>, ProviderError>;
}

/// 单个代理渠道的只读增量日志用量扫描接口。
/// 调用方统一传入可复用的 `line_buf`，扫描循环内必须通过 `line_buf.clear()` 复用容量。
pub trait UsageScanner: Send + Sync {
    fn agent_slug(&self) -> &'static str;
    fn discover_sources(&self) -> Result<Vec<PathBuf>, ProviderError>;
    fn scan_source(
        &self,
        source_path: &std::path::Path,
        cursor: &mut UsageScanCursor,
        line_buf: &mut String,
    ) -> Result<UsageScanBatch, ProviderError>;
}

/// 单次订阅额度探测结果。
#[derive(Debug, Clone)]
pub struct QuotaProbeOutcome {
    pub snapshot: Option<AgentQuotaSnapshot>,
    pub diagnostic: QuotaDiagnostic,
    pub reportable: bool,
    pub retry_after: Option<Duration>,
}

/// 15 渠道订阅额度探测接口。
pub trait QuotaProbe: Send + Sync {
    fn agent_slug(&self) -> &'static str;
    fn probe<'a>(&'a self, force_refresh: bool) -> BoxFuture<'a, QuotaProbeOutcome>;
}

/// 本机已安装代理探测、钩子/插件一键注入与 `doctor` 自检接口。
pub trait HookSetupManager: Send + Sync {
    fn detect_agents(&self) -> Result<Vec<MonitorStatusAgentInfo>, ProviderError>;
    fn setup_agent(&self, agent_slug: &str, uninstall: bool) -> MonitorStatusOpResult;
    fn status_snapshot(&self, results: Vec<MonitorStatusOpResult>) -> MonitorStatusConfigSnapshot;
    fn run_doctor(&self) -> DoctorReport;
}

#[cfg(test)]
mod tests {
    use crate::CODING_AGENT_CATALOG;

    #[test]
    fn catalog_covers_all_26_agents_21_hookable_and_15_quota_channels() {
        assert_eq!(CODING_AGENT_CATALOG.len(), 26);
        let hook_count = CODING_AGENT_CATALOG
            .iter()
            .filter(|a| a.supports_hook)
            .count();
        assert_eq!(hook_count, 21);
        let quota_count = CODING_AGENT_CATALOG
            .iter()
            .filter(|a| a.supports_quota)
            .count();
        assert_eq!(quota_count, 15);
    }
}
