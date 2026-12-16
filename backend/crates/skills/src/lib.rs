//! 轻芽技能管理与安全引擎契约：`<sha256>.tar.gz` 内容寻址归档、静态安全审计、`~/.qingya/skills/` 中央受管库、多代理引用计数投影与滚动快照回滚。

pub mod audit;
pub mod bundle;
pub mod clients;
pub mod deploy;
pub mod engine;
pub mod frontmatter;
pub mod hash;
pub mod market;
pub mod source_parser;

use std::future::Future;
use std::path::Path;
use std::pin::Pin;

use core_types::skill::{
    SkillAuditSummary, SkillBundleMeta, SkillConflictAction, SkillFetchPreviewResponse,
    SkillFetchRequest, SkillListSnapshotsResult, SkillPreviewApplyResult, SkillReadFileResult,
    SkillResolveConflictResult, SkillRestoreSnapshotResult, SkillScanResult, SkillSearchResponse,
};
use thiserror::Error;

pub use crate::audit::{audit_dir, audit_files, enforce_high_risk_policy, DefaultSecurityAuditor};
pub use crate::bundle::{
    pack_tar_gz_bytes, pack_tar_gz_file, unpack_archive_bytes, unpack_tar_gz_bytes,
    unpack_zip_bytes, BundleOptions,
};
pub use crate::clients::env::{SkillEnv, WslHome, WslMode};
pub use crate::clients::presets::{
    all_presets, all_specs, candidate_global_paths, candidate_global_targets,
    candidate_project_targets, core_mcp_presets, deploy_fallback_chain, effective_deploy_mode,
    lookup_preset, lookup_spec, primary_global_target, resolve_client_id, ProjectBinding,
    SkillClientSpec, SkillTargetRoot, TargetScope,
};
pub use crate::deploy::{
    apply_deploy, apply_remove, canonical_target_key, inspect_target, plan_deploy, plan_remove,
    resolve_conflict, DeployPlan, DeployRequest, DeployResult, OwnershipEntry, OwnershipLedger,
    RemovePlan, RemoveRequest, RemoveResult, ResolveConflictOutcome, ResolveConflictRequest,
    TargetInspection, TrackedCopyManifest,
};
pub use crate::engine::{ConflictResolveHint, LocalSkillProjectionEngine, SkillScanOptions};
pub use crate::frontmatter::{
    derive_skill_slug, find_skill_md_in_dir, parse_skill_file, parse_skill_markdown,
    resolve_unpacked_skill_root, validate_frontmatter, ParsedSkillMd, SkillFrontmatter,
};
pub use crate::hash::{
    compute_tree_sha256, compute_tree_sha256_from_files, is_binary_content,
    normalize_file_content_for_hash, normalize_text_crlf, sanitize_archive_rel_path,
    should_exclude_entry_name, should_exclude_rel_path, slugify_skill_name, TreeHashResult,
};
pub use crate::market::{
    check_remote_skill_update, preview_archive_bytes, preview_archive_bytes_with_bytes,
    preview_directory, preview_directory_with_bytes, DefaultSkillSourceResolver,
    MarketResolverConfig,
};
pub use crate::source_parser::{
    is_cloud_metadata_host, is_cloud_metadata_ip, is_private_or_special_ip, parse_source_input,
    validate_remote_fetch_url, validate_remote_fetch_url_with_dns, validate_remote_source,
    validate_resolved_ip, ParsedSource,
};

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

const _: fn() = || {
    fn assert_linked<T>() {}
    assert_linked::<flate2::read::GzDecoder<&[u8]>>();
    assert_linked::<tar::Archive<&[u8]>>();
    assert_linked::<zip::ZipArchive<std::io::Cursor<&[u8]>>>();
};

#[derive(Debug, Error)]
pub enum SkillError {
    #[error("归档安全阻断 (路径逃逸或超限): {0}")]
    ArchiveUnsafe(String),

    #[error("高风险静态安全审计未确认放行: {0}")]
    HighRiskBlocked(String),

    #[error("非法的技能标识或来源规范: {0}")]
    InvalidSpec(String),

    #[error("检测到 Fail-Closed 目标磁盘冲突: {0}")]
    TargetConflict(String),

    #[error("技能文件或快照不存在: {0}")]
    NotFound(String),

    #[error("I/O 操作错误: {0}")]
    Io(#[from] std::io::Error),

    #[error("底层系统原语错误: {0}")]
    Sys(#[from] sys::error::SysError),

    #[error("上游拉取请求错误: {0}")]
    Http(#[from] reqwest::Error),
}

#[derive(Debug, Clone)]
pub struct AuditedBundle {
    pub bundle: SkillBundleMeta,
    pub audit: SkillAuditSummary,
}

/// 技能归档包与目录树的静态安全审计接口（阻断 Zip/Tar-Slip、越界软链、检出隐藏字符/Bidi/管道执行/凭据外传/提示词劫持）。
pub trait StaticSecurityAuditor: Send + Sync {
    fn audit_tar_gz(&self, archive_bytes: &[u8]) -> Result<AuditedBundle, SkillError>;
    fn audit_directory(&self, dir_path: &Path) -> Result<AuditedBundle, SkillError>;
}

/// 多来源解析（`owner/repo`、`owner/repo@skill`、Git URL、`skills.sh` / `ClawHub`）与预检接口。
pub trait SkillSourceResolver: Send + Sync {
    fn search_markets<'a>(
        &'a self,
        query: &'a str,
        market: Option<&'a str>,
    ) -> BoxFuture<'a, Result<SkillSearchResponse, SkillError>>;

    fn fetch_preview<'a>(
        &'a self,
        req: &'a SkillFetchRequest,
    ) -> BoxFuture<'a, Result<SkillFetchPreviewResponse, SkillError>>;
}

/// 本机多代理目录（原生、Orca 多账号、Windows/WSL 跨边界、项目目录）Fail-Closed 投影与快照回滚接口。
pub trait SkillProjectionEngine: Send + Sync {
    fn scan_targets(
        &self,
        include_orca: bool,
        include_wsl: bool,
        include_projects: bool,
    ) -> Result<SkillScanResult, SkillError>;

    fn preview_or_apply(&self, apply: bool) -> Result<SkillPreviewApplyResult, SkillError>;

    fn read_skill_file(
        &self,
        skill_slug: &str,
        relative_path: &str,
        max_bytes: usize,
    ) -> Result<SkillReadFileResult, SkillError>;

    fn resolve_conflict(
        &self,
        conflict_id: &str,
        action: SkillConflictAction,
    ) -> Result<SkillResolveConflictResult, SkillError>;

    fn list_snapshots(&self) -> Result<SkillListSnapshotsResult, SkillError>;

    fn restore_snapshot(
        &self,
        snapshot_id: &str,
        expected_tree_sha256: Option<&str>,
    ) -> Result<SkillRestoreSnapshotResult, SkillError>;
}
