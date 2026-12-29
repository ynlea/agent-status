use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use utoipa::ToSchema;

use crate::common::TimestampMs;

pub const SKILL_DEFAULT_MAX_COMPRESSED_BYTES: i64 = 20 << 20;
pub const SKILL_DEFAULT_MAX_UNCOMPRESSED_BYTES: i64 = 64 << 20;
pub const SKILL_DEFAULT_MAX_FILE_COUNT: usize = 500;
pub const SKILL_READ_FILE_MAX_BYTES: usize = 48 * 1024;
pub const SKILL_MAX_SNAPSHOTS_PER_MACHINE: usize = 10;
pub const SKILL_DEFAULT_UPDATE_INTERVAL_HOURS: u32 = 24;
pub const SKILL_TRACKED_MANIFEST_FILENAME: &str = ".agent-status-skill.json";
pub const SKILL_DEFAULT_DATA_DIR_REL: &str = ".qingya/skills";
pub const SKILL_MANAGED_BY_IDENTIFIER: &str = "qingya";

/// 校验技能目录标识是否安全（1..=64 字符，小写字母或数字开头，禁止路径逃逸与保留目录名）。
pub fn is_valid_skill_slug(raw: &str) -> bool {
    let s = raw.trim();
    if s.is_empty() || s.len() > 64 {
        return false;
    }
    if matches!(s, "." | ".." | "synced" | ".system" | ".trash" | ".staging") {
        return false;
    }
    let mut chars = s.bytes();
    let Some(first) = chars.next() else {
        return false;
    };
    if !first.is_ascii_lowercase() && !first.is_ascii_digit() {
        return false;
    }
    chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-' || c == b'_')
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillScope {
    #[default]
    Global,
    DeviceLocal,
    Project,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillDeployMode {
    #[default]
    Auto,
    Symlink,
    Junction,
    Copy,
    External,
}

/// 目标磁盘路径五态分类（Fail-Closed 保护核心）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillTargetState {
    #[default]
    Absent,
    ManagedClean,
    ManagedDirty,
    SharedByOtherAgent,
    UnmanagedExternal,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillSourceKind {
    #[default]
    Github,
    Git,
    PrivateGit,
    Local,
    Archive,
    Market,
    ScanImport,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillSourceAuthType {
    #[default]
    None,
    Token,
    Basic,
    Ssh,
}

#[derive(
    Debug,
    Clone,
    Copy,
    Default,
    PartialEq,
    Eq,
    PartialOrd,
    Ord,
    Hash,
    Serialize,
    Deserialize,
    ToSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum SkillAuditSeverity {
    #[default]
    None,
    Low,
    Medium,
    High,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillAuditCategory {
    HiddenUnicode,
    BidiOverride,
    PipedExec,
    SensitiveExfil,
    PromptInjection,
    ArchiveSafety,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillConflictKind {
    ManagedDirty,
    UnmanagedExternal,
    BrokenTarget,
    HashMismatch,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillConflictAction {
    KeepLocal,
    AdoptToHub,
    SnapshotAndOverwrite,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillSyncState {
    #[default]
    Synced,
    Pending,
    Conflict,
    Error,
    Disabled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillSnapshotKind {
    Apply,
    Overwrite,
    #[serde(alias = "before_remove")]
    Remove,
    PreRestore,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillClientEnv {
    #[default]
    Native,
    Orca,
    Wsl,
    Project,
    Custom,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillApplyActionKind {
    Create,
    Update,
    Remove,
    DecrementRef,
    Conflict,
    Noop,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillImportItemStatus {
    Created,
    Updated,
    Skipped,
    Conflict,
    BlockedHighRisk,
    Failed,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SkillImportConflictPolicy {
    #[default]
    Skip,
    Overwrite,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillCustomClientConfig {
    pub id: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub global_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_path: Option<String>,
    #[serde(default)]
    pub deploy_mode: SkillDeployMode,
    #[serde(default)]
    pub max_scan_depth: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
}

/// 中心服务端技能管理全局设置。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillSettings {
    #[serde(default)]
    pub config_version: i64,
    #[serde(default)]
    pub default_deploy_mode: SkillDeployMode,
    pub enable_public_markets: bool,
    pub enable_skills_sh: bool,
    pub enable_clawhub: bool,
    pub auto_check_updates: bool,
    pub update_check_interval_hours: u32,
    pub block_high_risk_by_default: bool,
    pub max_bundle_compressed_bytes: i64,
    pub max_bundle_uncompressed_bytes: i64,
    pub max_bundle_file_count: usize,
    pub max_snapshots_per_machine: usize,
    #[serde(default)]
    pub sync_universal_global_dir: bool,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub workspace_agents: BTreeMap<String, Vec<String>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub managed_clients: BTreeMap<String, Vec<String>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub agent_deploy_modes: BTreeMap<String, SkillDeployMode>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub custom_clients: Vec<SkillCustomClientConfig>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

impl Default for SkillSettings {
    fn default() -> Self {
        Self {
            config_version: 0,
            default_deploy_mode: SkillDeployMode::Auto,
            enable_public_markets: true,
            enable_skills_sh: true,
            enable_clawhub: true,
            auto_check_updates: false,
            update_check_interval_hours: SKILL_DEFAULT_UPDATE_INTERVAL_HOURS,
            block_high_risk_by_default: true,
            max_bundle_compressed_bytes: SKILL_DEFAULT_MAX_COMPRESSED_BYTES,
            max_bundle_uncompressed_bytes: SKILL_DEFAULT_MAX_UNCOMPRESSED_BYTES,
            max_bundle_file_count: SKILL_DEFAULT_MAX_FILE_COUNT,
            max_snapshots_per_machine: SKILL_MAX_SNAPSHOTS_PER_MACHINE,
            sync_universal_global_dir: false,
            workspace_agents: BTreeMap::new(),
            managed_clients: BTreeMap::new(),
            agent_deploy_modes: BTreeMap::new(),
            custom_clients: Vec::new(),
            updated_at_ms: None,
        }
    }
}

/// 静态安全审计检出的单条风险项。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillAuditFinding {
    pub rule_id: String,
    pub severity: SkillAuditSeverity,
    pub category: SkillAuditCategory,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_path: Option<String>,
    #[serde(default)]
    pub line: usize,
    #[serde(default)]
    pub column: usize,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snippet: Option<String>,
}

/// 单个技能包静态安全审计汇总结论。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillAuditSummary {
    pub risk_level: SkillAuditSeverity,
    pub blocked_by_default: bool,
    #[serde(default)]
    pub acknowledged: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acknowledged_at_ms: Option<TimestampMs>,
    #[serde(default)]
    pub high_count: usize,
    #[serde(default)]
    pub medium_count: usize,
    #[serde(default)]
    pub low_count: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub findings: Vec<SkillAuditFinding>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audited_at_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillFileEntry {
    pub path: String,
    pub size: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default)]
    pub is_executable: bool,
    #[serde(default)]
    pub is_binary: bool,
}

/// 内容寻址技能归档包（`<sha256>.tar.gz`）描述符。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillBundleMeta {
    pub sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_sha256: Option<String>,
    pub compressed_bytes: i64,
    pub uncompressed_bytes: i64,
    pub file_count: usize,
    /// 按文本文件字节估算的上下文词元开销（仅计入非二进制文件，未采集时为空）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_tokens: Option<i64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<SkillFileEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at_ms: Option<TimestampMs>,
}

/// 根据文本文件字节大小粗估技能词元开销（优先计入非二进制文件）。
pub fn estimate_skill_tokens(files: &[SkillFileEntry], uncompressed_bytes: i64) -> Option<i64> {
    let text_bytes: i64 = if files.is_empty() {
        uncompressed_bytes.max(0)
    } else {
        files
            .iter()
            .filter(|f| !f.is_binary)
            .map(|f| f.size.max(0))
            .sum()
    };
    if text_bytes <= 0 {
        return None;
    }
    Some((text_bytes + 3) / 4)
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillOrigin {
    #[serde(default)]
    pub kind: SkillSourceKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub raw_input: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit_sha: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subpath: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub market_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub market_slug: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fetcher_machine_id: Option<String>,
}

/// 中心库受管技能完整元数据记录。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillRecord {
    #[serde(default)]
    pub id: String,
    pub slug: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub license: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compatibility: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allowed_tools: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub metadata: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    #[schema(value_type = Object)]
    pub extensions: BTreeMap<String, serde_json::Value>,
    #[serde(default)]
    pub scope: SkillScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deploy_mode: Option<SkillDeployMode>,
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default)]
    pub file_count: usize,
    #[serde(default)]
    pub total_bytes: i64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<SkillFileEntry>,
    #[serde(default)]
    pub origin: SkillOrigin,
    #[serde(default)]
    pub audit: SkillAuditSummary,
    #[serde(default)]
    pub update_available: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_remote_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_remote_commit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_checked_at_ms: Option<TimestampMs>,
    #[serde(default)]
    pub created_at_ms: TimestampMs,
    #[serde(default)]
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillSource {
    #[serde(default)]
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub kind: SkillSourceKind,
    pub repo_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subpath: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret_name: Option<String>,
    #[serde(default)]
    pub auth_type: SkillSourceAuthType,
    #[serde(default)]
    pub allow_private_net: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fetcher_machine_id: Option<String>,
    #[serde(default = "default_true_skill")]
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_synced_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    #[serde(default)]
    pub created_at_ms: TimestampMs,
    #[serde(default)]
    pub updated_at_ms: TimestampMs,
}

const fn default_true_skill() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillSourceUpsertRequest {
    pub source: SkillSource,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret_token: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillAssignment {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub skill_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    pub client_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_key: Option<String>,
    #[serde(default)]
    pub scope: SkillScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deploy_mode: Option<SkillDeployMode>,
    #[serde(default)]
    pub clear_machine_overrides: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillConflict {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_id: Option<String>,
    pub skill_slug: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    pub client_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_key: Option<String>,
    pub target_path: String,
    pub kind: SkillConflictKind,
    pub state: SkillTargetState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_tree_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deployed_tree_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_tree_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    pub detected_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillDeployedItem {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_id: Option<String>,
    pub slug: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub path: String,
    pub state: SkillTargetState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deploy_mode: Option<SkillDeployMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_sha256: Option<String>,
    #[serde(default)]
    pub read_only: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

/// 单台设备上某个编码代理目标（原生、Orca 多账号、WSL、项目目录）的技能投影状态。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillClientStatus {
    pub client_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_key: Option<String>,
    #[serde(default)]
    pub environment: SkillClientEnv,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_label: Option<String>,
    pub installed: bool,
    #[serde(default)]
    pub managed: bool,
    #[serde(default)]
    pub universal: bool,
    #[serde(default)]
    pub cross_boundary: bool,
    pub skills_dir: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canonical_dir: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shared_with_clients: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_deploy_mode: Option<SkillDeployMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effective_deploy_mode: Option<SkillDeployMode>,
    pub managed_count: usize,
    pub unmanaged_count: usize,
    #[serde(default)]
    pub conflict_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reload_hint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub deployed_skills: Vec<SkillDeployedItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillMachineStatus {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    #[serde(default)]
    pub online: bool,
    pub sync_state: SkillSyncState,
    pub config_version: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_hash: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub central_store_dir: Option<String>,
    pub managed_skill_count: usize,
    pub deployed_count: usize,
    pub unmanaged_count: usize,
    pub conflict_count: usize,
    #[serde(default)]
    pub snapshot_count: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pending_bundles: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub clients: Vec<SkillClientStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub universal_dir: Option<Box<SkillClientStatus>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub conflicts: Vec<SkillConflict>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_synced_at_ms: Option<TimestampMs>,
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillConfigSyncEnvelope {
    pub version: i64,
    pub config_hash: String,
    pub machine_id: String,
    pub generated_at_ms: TimestampMs,
    pub settings: SkillSettings,
    pub skills: Vec<SkillRecord>,
    pub assignments: Vec<SkillAssignment>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sources: Vec<SkillSource>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub project_roots: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub resolved_secrets: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillReportRequest {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    pub reported_at_ms: TimestampMs,
    pub status: SkillMachineStatus,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillReportResponse {
    pub ok: bool,
    pub config_version: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillSearchResult {
    pub id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slug: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub market: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subpath: Option<String>,
    pub install_spec: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub homepage_url: Option<String>,
    #[serde(default)]
    pub stars: usize,
    #[serde(default)]
    pub installs: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillSearchResponse {
    pub query: String,
    pub enabled: bool,
    pub items: Vec<SkillSearchResult>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillConfigSnapshot {
    pub version: i64,
    pub settings: SkillSettings,
    pub skills: Vec<SkillRecord>,
    pub assignments: Vec<SkillAssignment>,
    pub sources: Vec<SkillSource>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub machines: Vec<SkillMachineStatus>,
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillRecordsListResponse {
    pub version: i64,
    pub items: Vec<SkillRecord>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillAssignmentsListResponse {
    pub version: i64,
    pub items: Vec<SkillAssignment>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillSourcesListResponse {
    pub version: i64,
    pub items: Vec<SkillSource>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillMachinesOverviewResponse {
    pub config_version: i64,
    pub machines: Vec<SkillMachineStatus>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillBundleUploadResponse {
    pub ok: bool,
    pub bundle: SkillBundleMeta,
    #[serde(default)]
    pub reused: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audit: Option<SkillAuditSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggested_slug: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub license: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compatibility: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allowed_tools: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub metadata: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    #[schema(value_type = Object)]
    pub extensions: BTreeMap<String, serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub markdown_body: Option<String>,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillBatchAssignmentsRequest {
    pub items: Vec<SkillAssignment>,
    #[serde(default)]
    pub clear_machine_overrides: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillSyncTriggerRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillMutationResponse {
    pub ok: bool,
    pub version: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settings: Option<SkillSettings>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill: Option<SkillRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assignment: Option<SkillAssignment>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<SkillSource>,
    #[serde(default)]
    pub overrides_cleared: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillFetchRequest {
    pub source_input: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subpath: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fetcher_machine_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillFetchPreviewResponse {
    pub ok: bool,
    pub suggested_slug: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub license: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compatibility: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allowed_tools: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub metadata: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    #[schema(value_type = Object)]
    pub extensions: BTreeMap<String, serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub markdown_body: Option<String>,
    #[serde(default)]
    pub truncated: bool,
    pub origin: SkillOrigin,
    pub bundle: SkillBundleMeta,
    pub audit: SkillAuditSummary,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub available_paths: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillInstallRequest {
    pub slug: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub scope: SkillScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deploy_mode: Option<SkillDeployMode>,
    pub bundle_sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_sha256: Option<String>,
    #[serde(default)]
    pub origin: SkillOrigin,
    #[serde(default)]
    pub audit: SkillAuditSummary,
    #[serde(default)]
    pub allow_high_risk: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub assignments: Vec<SkillAssignment>,
    #[serde(default)]
    pub overwrite: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillImportSelection {
    pub candidate_id: String,
    pub slug: String,
    pub source_path: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub relink_paths: Vec<String>,
    pub scope: SkillScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub target_clients: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    #[serde(default)]
    pub overwrite: bool,
    #[serde(default)]
    pub conflict_policy: SkillImportConflictPolicy,
    #[serde(default)]
    pub allow_high_risk: bool,
    #[serde(default)]
    pub relink_sources: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillCommandPayload {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_slug: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<SkillScope>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default)]
    pub include_project_skills: bool,
    #[serde(default)]
    pub include_wsl: bool,
    #[serde(default)]
    pub include_orca: bool,
    #[serde(default)]
    pub include_unmanaged: bool,
    #[serde(default)]
    pub skip_candidates: bool,
    #[serde(default)]
    pub force: bool,
    #[serde(default)]
    pub apply: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_version: Option<i64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub imports: Vec<SkillImportSelection>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_input: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subpath: Option<String>,
    #[serde(default)]
    pub upload_bundle: bool,
    #[serde(default)]
    pub allow_high_risk: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relative_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_bytes: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conflict_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conflict_action: Option<SkillConflictAction>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skill_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_tree_sha256: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillScanCandidate {
    pub id: String,
    pub slug: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub client_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_key: Option<String>,
    pub environment: SkillClientEnv,
    pub source_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canonical_path: Option<String>,
    pub state: SkillTargetState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_sha256: Option<String>,
    pub file_count: usize,
    pub total_bytes: i64,
    #[serde(default)]
    pub read_only: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default)]
    pub already_in_hub: bool,
    #[serde(default)]
    pub audit: SkillAuditSummary,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillScanDuplicateGroup {
    pub slug: String,
    pub identical_content: bool,
    pub distinct_hash_count: usize,
    pub candidates: Vec<SkillScanCandidate>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillScanResult {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub central_store_dir: Option<String>,
    pub clients: Vec<SkillClientStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub universal_dir: Option<SkillClientStatus>,
    pub candidates: Vec<SkillScanCandidate>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub duplicate_groups: Vec<SkillScanDuplicateGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub conflicts: Vec<SkillConflict>,
    pub scanned_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillImportItemResult {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate_id: Option<String>,
    pub slug: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<SkillScope>,
    pub status: SkillImportItemStatus,
    #[serde(default)]
    pub relinked: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillImportCommitItem {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate_id: Option<String>,
    pub record: SkillRecord,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub assignments: Vec<SkillAssignment>,
    #[serde(default)]
    pub overwrite: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_sha256: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SkillImportCommitRequest {
    pub machine_id: String,
    pub items: Vec<SkillImportCommitItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillImportCommitResponse {
    pub ok: bool,
    pub config_version: i64,
    pub created: usize,
    pub updated: usize,
    pub skipped: usize,
    #[serde(default)]
    pub conflict: usize,
    #[serde(default)]
    pub failed: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub imported_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub items: Vec<SkillImportItemResult>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillApplyAction {
    pub skill_id: String,
    pub skill_slug: String,
    pub client_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_key: Option<String>,
    pub target_path: String,
    pub action: SkillApplyActionKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deploy_mode: Option<SkillDeployMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_state: Option<SkillTargetState>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_state: Option<SkillTargetState>,
    #[serde(default)]
    pub shared_ref_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillPreviewApplyResult {
    pub ok: bool,
    pub dry_run: bool,
    pub config_version: i64,
    pub actions: Vec<SkillApplyAction>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub conflicts: Vec<SkillConflict>,
    pub applied_count: usize,
    pub conflict_count: usize,
    pub skipped_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillReadFileResult {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_slug: Option<String>,
    pub relative_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content: Option<String>,
    pub total_bytes: i64,
    pub read_bytes: usize,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default)]
    pub binary: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillResolveConflictResult {
    pub ok: bool,
    pub conflict_id: String,
    pub action: SkillConflictAction,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_id: Option<String>,
    pub skill_slug: String,
    pub target_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_state: Option<SkillTargetState>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adopted_tree_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adopted_bundle_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audit: Option<SkillAuditSummary>,
    #[serde(default)]
    pub config_version: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillUpdateCheckItem {
    pub skill_id: String,
    pub skill_slug: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_commit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_commit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_tree_hash: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_tree_hash: Option<String>,
    pub update_available: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillCheckUpdatesRequest {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skill_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillCheckUpdatesResponse {
    pub ok: bool,
    pub checked_count: usize,
    pub updates_found: usize,
    pub items: Vec<SkillUpdateCheckItem>,
    pub checked_at_ms: TimestampMs,
}

/// 滚动技能回滚快照元数据。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillSnapshotMeta {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_id: Option<String>,
    pub skill_slug: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_key: Option<String>,
    pub target_path: String,
    pub kind: SkillSnapshotKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_sha256: Option<String>,
    pub file_count: usize,
    pub total_bytes: i64,
    pub existed_before: bool,
    #[serde(default)]
    pub matches_current: bool,
    pub created_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillListSnapshotsResult {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    pub items: Vec<SkillSnapshotMeta>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SkillRestoreSnapshotResult {
    pub ok: bool,
    pub restored_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_slug: Option<String>,
    pub target_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pre_restore_snapshot_id: Option<String>,
    #[serde(default)]
    pub removed_target: bool,
    #[serde(default)]
    pub already_matched: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub restored_tree_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}
