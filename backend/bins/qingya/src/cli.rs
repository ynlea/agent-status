use std::path::PathBuf;

use clap::{Args, Parser, Subcommand};
use core_types::local::DEFAULT_LOCAL_LISTEN_ADDR;

/// 轻芽（Qingya）单二进制后端：多设备编码代理状态、用量洞察、15 渠道订阅额度、技能审计与 MCP 网关。
#[derive(Debug, Parser)]
#[command(
    name = "qingya",
    version = env!("QINGYA_BUILD_VERSION"),
    about,
    propagate_version = true
)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Commands,
}

#[derive(Debug, Subcommand)]
pub enum Commands {
    /// 启动多设备汇聚中心服务端（HTTP REST v2 + 统一 `/api/v2/ws` 实时推送）
    Serve(ServeArgs),
    /// 启动开发机常驻采集端（状态引擎、26 代理增量用量、15 渠道额度、本地 MCP 网关与技能投影）
    Monitor(MonitorArgs),
    /// 启动桌面客户端内嵌单进程模式（回环本地存储 + 回环服务端 + 本机采集器 + 原子就绪文件）
    Local(LocalArgs),
    /// 纯同步毫秒级代理钩子信号写入（不初始化异步运行时，零网络请求，始终宽松退出 0）
    Hook(HookArgs),
    /// 纯同步毫秒级状态栏额度快照写入（不初始化异步运行时，零网络请求，始终宽松退出 0）
    Statusline(StatuslineArgs),
    /// 本地与远程 MCP 协议网关命令行运维工具
    Mcp(McpArgs),
    /// 技能包静态安全审计、扫描、同步与快照回滚工具
    Skill(SkillArgs),
    /// 执行 15 渠道本地订阅额度实时探测并输出快照与诊断信息
    Quota(QuotaArgs),
    /// 探测本机已安装代理并自动配置或卸载状态钩子与插件
    Setup(SetupArgs),
    /// 执行本机信号目录往返、权限与代理接入健康诊断
    Doctor(DoctorArgs),
    /// 导出由后端代码结构自动生成的完整 OpenAPI v2 JSON 规范
    Openapi(OpenapiArgs),
}

#[derive(Debug, Clone, Args)]
pub struct ServeArgs {
    #[arg(long, env = "QINGYA_ADDR", default_value = "0.0.0.0:8080")]
    pub addr: String,

    #[arg(long, env = "QINGYA_KEY")]
    pub key: Option<String>,

    #[arg(long, env = "QINGYA_SECRET_KEY")]
    pub secret_key: Option<String>,

    #[arg(long, env = "QINGYA_DB", default_value = "qingya.db")]
    pub db: PathBuf,

    #[arg(long, env = "QINGYA_PUBLIC_URL")]
    pub public_url: Option<String>,

    #[arg(
        long,
        env = "QINGYA_RELEASE_REPO",
        default_value = "ynlea/agent-status"
    )]
    pub release_repo: String,

    #[arg(long, env = "QINGYA_RELEASE_CACHE_DIR")]
    pub release_cache_dir: Option<PathBuf>,

    #[arg(long, env = "QINGYA_RELEASE_BASE_URL")]
    pub release_base_url: Option<String>,

    #[arg(long, env = "QINGYA_HISTORY_TTL_SEC", default_value_t = 86_400)]
    pub history_ttl_sec: i64,

    #[arg(long, env = "QINGYA_HISTORY_MAX", default_value_t = 50)]
    pub history_max: usize,

    #[arg(long, env = "QINGYA_OFFLINE_AFTER_SEC", default_value_t = 180)]
    pub offline_after_sec: i64,

    #[arg(long, env = "QINGYA_CLEANUP_EVERY_SEC", default_value_t = 30)]
    pub cleanup_every_sec: u64,

    /// 是否自动同步 OpenRouter 公开价表（默认开启；离线环境可设 `QINGYA_AUTO_PRICING_OPENROUTER=false` 关闭）
    #[arg(long, env = "QINGYA_AUTO_PRICING_OPENROUTER", default_value_t = true)]
    pub pricing_sync: bool,

    /// 是否自动同步 LiteLLM 公开价表（默认开启；离线环境可设 `QINGYA_AUTO_PRICING_LITELLM=false` 关闭）
    #[arg(long, env = "QINGYA_AUTO_PRICING_LITELLM", default_value_t = true)]
    pub pricing_litellm_sync: bool,
}

#[derive(Debug, Clone, Args)]
pub struct MonitorArgs {
    #[arg(long, env = "QINGYA_MONITOR_CONFIG", default_value = "monitor.json")]
    pub config: PathBuf,

    #[arg(long)]
    pub once: bool,

    #[arg(long)]
    pub print_sessions: bool,

    #[arg(long)]
    pub self_check: bool,

    #[arg(long)]
    pub pair: Option<String>,

    #[arg(long, env = "QINGYA_SERVER_URL")]
    pub server: Option<String>,

    #[arg(long)]
    pub name: Option<String>,

    #[arg(long)]
    pub machine_id: Option<String>,

    #[arg(long)]
    pub start: bool,
}

#[derive(Debug, Clone, Args)]
pub struct LocalArgs {
    #[arg(long, env = "QINGYA_MONITOR_CONFIG", default_value = "monitor.json")]
    pub config: PathBuf,

    #[arg(long, env = "QINGYA_LOCAL_ADDR", default_value = DEFAULT_LOCAL_LISTEN_ADDR)]
    pub addr: String,

    #[arg(long, env = "QINGYA_LOCAL_DB")]
    pub db: Option<PathBuf>,

    #[arg(long, env = "QINGYA_LOCAL_READY_FILE")]
    pub ready_file: Option<PathBuf>,
}

#[derive(Debug, Clone, Args)]
pub struct HookArgs {
    #[arg(long, default_value = "claude")]
    pub agent: String,

    #[arg(long)]
    pub event: Option<String>,

    #[arg(long, env = "QINGYA_MARKERS_DIR")]
    pub markers_dir: Option<PathBuf>,

    #[arg(long, env = "QINGYA_MONITOR_CONFIG")]
    pub config: Option<PathBuf>,
}

#[derive(Debug, Clone, Args)]
pub struct StatuslineArgs {
    #[arg(long)]
    pub agent: Option<String>,

    #[arg(long, env = "QINGYA_QUOTA_PUSH_DIR")]
    pub push_dir: Option<PathBuf>,

    #[arg(long, env = "QINGYA_MARKERS_DIR")]
    pub markers_dir: Option<PathBuf>,

    #[arg(long, env = "QINGYA_MONITOR_CONFIG")]
    pub config: Option<PathBuf>,
}

#[derive(Debug, Clone, Args)]
pub struct McpArgs {
    #[arg(long, global = true, env = "QINGYA_MONITOR_CONFIG", default_value = "monitor.json")]
    pub config: PathBuf,

    #[command(subcommand)]
    pub action: McpSubcommand,
}

#[derive(Debug, Clone, Subcommand)]
pub enum McpSubcommand {
    /// 查看本地 MCP 网关监听状态与生效配置
    Status {
        #[arg(long)]
        json: bool,
    },
    /// 立即从中心服务端拉取并缓存本机 MCP 同步信封
    Sync {
        #[arg(long)]
        json: bool,
    },
    /// 探测本机 16 个预设客户端安装与接入状态
    Detect {
        #[arg(long)]
        json: bool,
    },
    /// 只读扫描本机现有客户端配置并生成脱敏导入候选
    Scan {
        #[arg(long)]
        json: bool,
    },
    /// 预览、写入或移除指定客户端的 MCP 网关接入配置
    Setup {
        #[arg(long)]
        client: String,
        #[arg(long)]
        target_path: Option<String>,
        #[arg(long)]
        server_key: Option<String>,
        #[arg(long)]
        token_id: Option<String>,
        #[arg(long)]
        archive_old: bool,
        #[arg(long)]
        unapply: bool,
        #[arg(long)]
        dry_run: bool,
        #[arg(long)]
        json: bool,
    },
    /// 查看客户端配置文件回滚快照列表
    Snapshots {
        #[arg(long)]
        json: bool,
    },
    /// 按快照 ID 安全回滚客户端配置文件
    Rollback {
        #[arg(long)]
        snapshot_id: String,
        #[arg(long)]
        json: bool,
    },
    /// 向运行中的本地网关下发休眠全部托管与 stdio 服务指令
    SleepAll {
        #[arg(long)]
        include_always_on: bool,
    },
}

#[derive(Debug, Clone, Args)]
pub struct SkillArgs {
    #[arg(long, global = true, env = "QINGYA_MONITOR_CONFIG", default_value = "monitor.json")]
    pub config: PathBuf,

    #[command(subcommand)]
    pub action: SkillSubcommand,
}

#[derive(Debug, Clone, Subcommand)]
pub enum SkillSubcommand {
    /// 查看本地技能中央库、同步版本与各代理目录状态
    Status {
        #[arg(long)]
        json: bool,
    },
    /// 只读扫描本机全部编码代理技能目录并执行去重与静态安全审计
    Scan {
        #[arg(long, default_value_t = true)]
        projects: bool,
        #[arg(long)]
        no_orca: bool,
        #[arg(long)]
        no_wsl: bool,
        #[arg(long)]
        json: bool,
    },
    /// 拉取最新期望配置并收敛分发（支持 `--dry-run` 只读预览）
    Sync {
        #[arg(long)]
        dry_run: bool,
        #[arg(long)]
        json: bool,
    },
    /// 列出本地受管中央技能库中的全部技能
    List {
        #[arg(long)]
        json: bool,
    },
    /// 查看本机滚动技能快照列表
    Snapshots {
        #[arg(long)]
        json: bool,
    },
    /// 按快照 ID 安全回滚指定代理技能目录
    Rollback {
        #[arg(long)]
        snapshot_id: String,
        #[arg(long)]
        json: bool,
    },
    /// 对本地技能目录或归档包（.tar.gz/.zip）执行静态安全审计
    Audit {
        #[arg(long)]
        path: PathBuf,
        #[arg(long)]
        json: bool,
    },
    /// 从 Git 仓库、公共市场或本地路径拉取技能预览（可选上传归档包至中心服务端）
    Fetch {
        #[arg(long)]
        source: String,
        #[arg(long)]
        source_id: Option<String>,
        #[arg(long)]
        git_ref: Option<String>,
        #[arg(long)]
        subpath: Option<String>,
        #[arg(long)]
        upload: bool,
        #[arg(long)]
        json: bool,
    },
    /// 只读读取指定技能目录中的文本文件（如 SKILL.md）
    ReadFile {
        #[arg(long)]
        skill: String,
        #[arg(long, default_value = "SKILL.md")]
        path: String,
        #[arg(long, default_value_t = 49_152)]
        max_bytes: usize,
        #[arg(long)]
        json: bool,
    },
    /// 按冲突 ID 执行技能冲突处置（keep_local / adopt_to_hub / snapshot_and_overwrite）
    ResolveConflict {
        #[arg(long)]
        conflict_id: String,
        #[arg(long)]
        action: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Clone, Args)]
pub struct QuotaArgs {
    #[arg(long, env = "QINGYA_MONITOR_CONFIG", default_value = "monitor.json")]
    pub config: PathBuf,

    /// 仅探测指定代理（如 claude / codex / gemini / copilot / antigravity）
    #[arg(long)]
    pub agent: Option<String>,

    /// 强制跳过缓存直接实时刷新
    #[arg(long)]
    pub force: bool,

    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Args)]
pub struct SetupArgs {
    #[arg(long, env = "QINGYA_MONITOR_CONFIG", default_value = "monitor.json")]
    pub config: PathBuf,

    #[arg(long)]
    pub detect: bool,

    #[arg(long)]
    pub all: bool,

    #[arg(long, value_delimiter = ',')]
    pub agent: Vec<String>,

    #[arg(long)]
    pub uninstall: bool,

    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Args)]
pub struct DoctorArgs {
    #[arg(long, env = "QINGYA_MONITOR_CONFIG", default_value = "monitor.json")]
    pub config: PathBuf,

    #[arg(long, env = "QINGYA_MARKERS_DIR")]
    pub markers_dir: Option<PathBuf>,

    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Args)]
pub struct OpenapiArgs {
    /// 可选输出文件路径（通过同目录原子重命名落盘）；省略时输出到标准输出
    #[arg(long, short = 'o')]
    pub output: Option<PathBuf>,

    /// 输出单行紧凑 JSON（默认格式化缩进）
    #[arg(long)]
    pub compact: bool,
}
