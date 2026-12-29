//! 共享物理目录引用计数账本（`OwnershipLedger`）、五态磁盘探测、单技能投影分发、移除仲裁与 Fail-Closed 三选一冲突解决。

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use core_types::skill::{
    is_valid_skill_slug, SkillApplyActionKind, SkillAuditSummary, SkillConflict,
    SkillConflictAction, SkillConflictKind, SkillDeployMode, SkillTargetState,
    SKILL_MANAGED_BY_IDENTIFIER, SKILL_TRACKED_MANIFEST_FILENAME,
};
use foldhash::{HashSet, HashSetExt};
use serde::{Deserialize, Serialize};

use crate::audit::audit_dir;
use crate::clients::env::host_os_name;
use crate::clients::presets::deploy_fallback_chain;
use crate::clients::snapshots::{remove_path_entry, swap_path_atomically};
#[cfg(unix)]
use crate::hash::metadata_is_executable;
use crate::hash::{
    compute_tree_sha256, is_path_within_root, is_symlink_or_reparse, now_epoch_ms, random_hex,
    should_exclude_entry_name, SKILL_QINGYA_MANIFEST_FILENAME,
};
use crate::SkillError;

/// 写入受管副本根目录 `.agent-status-skill.json` 的追踪清单（用于识别受管副本与本地脏改）。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrackedCopyManifest {
    pub managed_by: String,
    #[serde(default)]
    pub schema_version: u32,
    pub skill_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub skill_slug: String,
    #[serde(alias = "deployed_tree_sha256")]
    pub deployed_sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deploy_mode: Option<SkillDeployMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub central_path: Option<String>,
    #[serde(default)]
    pub deployed_at_ms: i64,
}

fn is_managed_by_qingya(managed_by: &str) -> bool {
    matches!(
        managed_by.trim().to_ascii_lowercase().as_str(),
        "qingya" | "agent-status" | "qingya-skills"
    ) || managed_by
        .trim()
        .eq_ignore_ascii_case(SKILL_MANAGED_BY_IDENTIFIER)
}

/// 读取技能目录下的受管副本追踪清单（优先 `.agent-status-skill.json`，兼容 `.qingya-skill.json`）。
pub fn read_tracked_manifest(
    skill_dir: &Path,
) -> Result<Option<TrackedCopyManifest>, SkillError> {
    for fname in [
        SKILL_TRACKED_MANIFEST_FILENAME,
        SKILL_QINGYA_MANIFEST_FILENAME,
    ] {
        let mpath = skill_dir.join(fname);
        match fs::read(&mpath) {
            Ok(data) => {
                let parsed = serde_json::from_slice::<TrackedCopyManifest>(&data).map_err(|err| {
                    SkillError::TargetConflict(format!(
                        "受管追踪清单损坏 ({}): {err}",
                        mpath.display()
                    ))
                })?;
                return Ok(Some(parsed));
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(err) => return Err(SkillError::Io(err)),
        }
    }
    Ok(None)
}

/// 原子写入 `.agent-status-skill.json` 受管副本追踪清单。
pub fn write_tracked_manifest(
    skill_dir: &Path,
    mut manifest: TrackedCopyManifest,
) -> Result<(), SkillError> {
    if manifest.managed_by.trim().is_empty() {
        manifest.managed_by = SKILL_MANAGED_BY_IDENTIFIER.to_owned();
    }
    if manifest.skill_id.trim().is_empty() {
        manifest.skill_id = manifest.skill_slug.clone();
    }
    if manifest.schema_version == 0 {
        manifest.schema_version = 1;
    }
    if manifest.deploy_mode.is_none() {
        manifest.deploy_mode = Some(SkillDeployMode::Copy);
    }
    if manifest.deployed_at_ms <= 0 {
        manifest.deployed_at_ms = now_epoch_ms();
    }
    let mut data = serde_json::to_vec_pretty(&manifest)
        .map_err(|err| SkillError::InvalidSpec(format!("序列化受管清单失败: {err}")))?;
    data.push(b'\n');
    let mpath = skill_dir.join(SKILL_TRACKED_MANIFEST_FILENAME);
    sys::fs_atomic::write_atomic_mode(&mpath, &data, 0o644)?;
    Ok(())
}

// ---- 共享物理目录引用计数账本（ownership.json） ----

/// 单个物理目标技能目录的托管元信息与引用代理列表。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct OwnershipEntry {
    pub canonical_key: String,
    pub target_path: String,
    pub skill_id: String,
    pub skill_slug: String,
    pub deploy_mode: SkillDeployMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub central_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deployed_tree_sha256: Option<String>,
    #[serde(default)]
    pub refs: Vec<String>,
    #[serde(default)]
    pub updated_at_ms: i64,
}

/// 维护本机受管部署目标的物理路径引用计数，支撑 `~/.agents/skills/` 多代理共享合并与安全扣减。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OwnershipLedger {
    #[serde(default = "default_ledger_schema_version")]
    pub schema_version: u32,
    #[serde(default)]
    pub entries: BTreeMap<String, OwnershipEntry>,
    #[serde(default)]
    pub updated_at_ms: i64,
}

fn default_ledger_schema_version() -> u32 {
    1
}

impl Default for OwnershipLedger {
    fn default() -> Self {
        Self::new()
    }
}

impl OwnershipLedger {
    pub fn new() -> Self {
        Self {
            schema_version: 1,
            entries: BTreeMap::new(),
            updated_at_ms: now_epoch_ms(),
        }
    }

    /// 从磁盘加载所有权账本；不存在或为空文件时返回空账本。
    pub fn load(path: &Path) -> Result<Self, SkillError> {
        let data = match fs::read(path) {
            Ok(d) => d,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Self::new()),
            Err(err) => return Err(SkillError::Io(err)),
        };
        if data.iter().all(u8::is_ascii_whitespace) {
            return Ok(Self::new());
        }
        let mut ledger: Self = serde_json::from_slice(&data).map_err(|err| {
            SkillError::InvalidSpec(format!("所有权账本损坏 ({}): {err}", path.display()))
        })?;
        if ledger.schema_version == 0 {
            ledger.schema_version = 1;
        }
        Ok(ledger)
    }

    /// 原子持久化所有权账本（`0600` 权限）。
    pub fn save(&mut self, path: &Path) -> Result<(), SkillError> {
        self.updated_at_ms = now_epoch_ms();
        let mut data = serde_json::to_vec_pretty(self)
            .map_err(|err| SkillError::InvalidSpec(format!("序列化所有权账本失败: {err}")))?;
        data.push(b'\n');
        sys::fs_atomic::write_atomic(path, &data)?;
        Ok(())
    }

    /// 为规范物理路径登记代理引用（自动去重并排序）。
    pub fn add_ref(&mut self, canonical_key: &str, mut entry: OwnershipEntry, ref_id: &str) {
        let now = now_epoch_ms();
        if let Some(existing) = self.entries.get_mut(canonical_key) {
            if !entry.target_path.is_empty() {
                existing.target_path = entry.target_path;
            }
            if !entry.skill_id.is_empty() {
                existing.skill_id = entry.skill_id;
            }
            if !entry.skill_slug.is_empty() {
                existing.skill_slug = entry.skill_slug;
            }
            existing.deploy_mode = entry.deploy_mode;
            if entry.central_path.is_some() {
                existing.central_path = entry.central_path;
            }
            if entry.deployed_tree_sha256.is_some() {
                existing.deployed_tree_sha256 = entry.deployed_tree_sha256;
            }
            if !ref_id.is_empty() && !existing.refs.iter().any(|r| r == ref_id) {
                existing.refs.push(ref_id.to_owned());
                existing.refs.sort();
            }
            existing.updated_at_ms = now;
        } else {
            entry.canonical_key = canonical_key.to_owned();
            entry.refs = if ref_id.is_empty() {
                Vec::new()
            } else {
                vec![ref_id.to_owned()]
            };
            entry.updated_at_ms = now;
            self.entries.insert(canonical_key.to_owned(), entry);
        }
        self.updated_at_ms = now;
    }

    /// 扣减某个代理对共享物理路径的引用计数；仅当引用归零时才移除账本条目。
    pub fn decrement_ref(&mut self, canonical_key: &str, ref_id: &str) -> (Vec<String>, bool) {
        let Some(existing) = self.entries.get_mut(canonical_key) else {
            return (Vec::new(), false);
        };
        existing.refs.retain(|r| r != ref_id);
        let now = now_epoch_ms();
        self.updated_at_ms = now;
        if existing.refs.is_empty() {
            let _ = self.entries.remove(canonical_key);
            (Vec::new(), true)
        } else {
            existing.updated_at_ms = now;
            (existing.refs.clone(), false)
        }
    }

    /// 返回除 `exclude_ref_id` 外仍引用该物理路径的其他代理标识列表。
    pub fn other_refs(&self, canonical_key: &str, exclude_ref_id: &str) -> Vec<String> {
        self.entries
            .get(canonical_key)
            .map(|e| {
                e.refs
                    .iter()
                    .filter(|r| r.as_str() != exclude_ref_id)
                    .cloned()
                    .collect()
            })
            .unwrap_or_default()
    }

    pub fn has_other_refs(&self, canonical_key: &str, exclude_ref_id: &str) -> bool {
        !self.other_refs(canonical_key, exclude_ref_id).is_empty()
    }

    pub fn refs_for(&self, canonical_key: &str) -> Vec<String> {
        self.entries
            .get(canonical_key)
            .map(|e| e.refs.clone())
            .unwrap_or_default()
    }

    pub fn active_ref_count(&self, canonical_key: &str) -> usize {
        self.entries.get(canonical_key).map_or(0, |e| e.refs.len())
    }
}

/// 计算 `<parent_dir>/<slug>` 的规范物理路径键，确保共享同一真实目录的代理命中同一条引用计数记录。
pub fn canonical_target_key(parent_dir: &Path, slug: &str) -> String {
    let resolved_parent = resolve_deepest_existing_symlinks(parent_dir);
    resolved_parent.join(slug).to_string_lossy().into_owned()
}

fn resolve_deepest_existing_symlinks(path: &Path) -> PathBuf {
    let abs = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .map(|cwd| cwd.join(path))
            .unwrap_or_else(|_| path.to_path_buf())
    };
    if let Ok(real) = fs::canonicalize(&abs) {
        return real;
    }
    let mut suffix: Vec<std::ffi::OsString> = Vec::new();
    let mut cur = abs.clone();
    while let Some(parent) = cur.parent() {
        if parent == cur {
            break;
        }
        if let Some(name) = cur.file_name() {
            suffix.push(name.to_os_string());
        }
        cur = parent.to_path_buf();
        if let Ok(mut real) = fs::canonicalize(&cur) {
            for seg in suffix.iter().rev() {
                real.push(seg);
            }
            return real;
        }
    }
    abs
}

// ---- 目标路径五态只读探测 ----

/// 对单个代理技能目标路径只读探测后的完整状态。
#[derive(Debug, Clone)]
pub struct TargetInspection {
    pub target_path: String,
    pub canonical_key: String,
    pub state: SkillTargetState,
    pub deploy_mode: Option<SkillDeployMode>,
    pub is_symlink: bool,
    pub symlink_target: Option<String>,
    pub current_tree_sha256: Option<String>,
    pub deployed_tree_sha256: Option<String>,
    pub manifest: Option<TrackedCopyManifest>,
    pub other_refs: Vec<String>,
    pub reason: Option<String>,
}

/// 以 Fail-Closed 原则只读探测目标技能路径的五态状态，绝不修改磁盘。
pub fn inspect_target(
    target_path: &Path,
    central_skill_dir: &Path,
    ledger: &OwnershipLedger,
    ref_id: &str,
) -> Result<TargetInspection, SkillError> {
    inspect_target_with_tree(target_path, central_skill_dir, ledger, ref_id, None)
}

/// 复用已计算的目录树哈希探测五态状态，避免扫描阶段重复遍历读盘。
pub fn inspect_target_with_tree(
    target_path: &Path,
    central_skill_dir: &Path,
    ledger: &OwnershipLedger,
    ref_id: &str,
    precomputed_tree_sha256: Option<&str>,
) -> Result<TargetInspection, SkillError> {
    let parent_dir = target_path.parent().unwrap_or_else(|| Path::new("."));
    let slug = target_path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let canon_key = canonical_target_key(parent_dir, &slug);
    let other_refs = ledger.other_refs(&canon_key, ref_id);

    let mut insp = TargetInspection {
        target_path: target_path.to_string_lossy().into_owned(),
        canonical_key: canon_key.clone(),
        state: SkillTargetState::Absent,
        deploy_mode: None,
        is_symlink: false,
        symlink_target: None,
        current_tree_sha256: None,
        deployed_tree_sha256: None,
        manifest: None,
        other_refs,
        reason: None,
    };

    let lmeta = match fs::symlink_metadata(target_path) {
        Ok(m) => m,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(insp),
        Err(err) => return Err(SkillError::Io(err)),
    };

    let resolve_tree = |path: &Path| -> Result<String, SkillError> {
        if let Some(sha) = precomputed_tree_sha256.filter(|s| !s.is_empty()) {
            Ok(sha.to_owned())
        } else {
            compute_tree_sha256(path).map(|h| h.tree_sha256)
        }
    };

    // 1. 符号链接判定
    if lmeta.file_type().is_symlink() {
        insp.is_symlink = true;
        let link_target = fs::read_link(target_path)
            .ok()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        insp.symlink_target = Some(link_target.clone());

        if symlink_points_to_central(
            target_path,
            &link_target,
            central_skill_dir,
            ledger,
            &canon_key,
        ) {
            insp.state = SkillTargetState::ManagedClean;
            insp.deploy_mode = Some(SkillDeployMode::Symlink);
            match resolve_tree(target_path) {
                Ok(sha) => {
                    insp.current_tree_sha256 = Some(sha.clone());
                    insp.deployed_tree_sha256 = Some(sha);
                }
                Err(_) => {
                    insp.reason = Some("受管软链接指向的中央技能库目录已不存在".to_owned());
                }
            }
            return Ok(insp);
        }

        insp.state = SkillTargetState::UnmanagedExternal;
        insp.deploy_mode = Some(SkillDeployMode::External);
        insp.reason = Some(format!(
            "目标位置存在指向中央库外部（{link_target}）的软链接，已暂停覆盖"
        ));
        if let Ok(sha) = resolve_tree(target_path) {
            insp.current_tree_sha256 = Some(sha);
        }
        return Ok(insp);
    }

    // 2. Windows NTFS 目录联接（重解析点）判定
    if is_symlink_or_reparse(&lmeta) {
        if let Ok(resolved) = fs::canonicalize(target_path) {
            if same_canonical_path(&resolved, central_skill_dir) {
                insp.state = SkillTargetState::ManagedClean;
                insp.deploy_mode = Some(SkillDeployMode::Junction);
                if let Ok(sha) = resolve_tree(&resolved) {
                    insp.current_tree_sha256 = Some(sha.clone());
                    insp.deployed_tree_sha256 = Some(sha);
                }
                return Ok(insp);
            }
        }
        insp.state = SkillTargetState::UnmanagedExternal;
        insp.deploy_mode = Some(SkillDeployMode::External);
        insp.reason = Some("目标位置存在指向中央库外部的目录联接，已暂停覆盖".to_owned());
        return Ok(insp);
    }

    // 3. 普通目录：依据 `.agent-status-skill.json` 与 live TreeSHA256 区分干净副本 / 脏改副本 / 未托管外部目录
    if lmeta.is_dir() {
        match read_tracked_manifest(target_path) {
            Err(err) => {
                insp.state = SkillTargetState::ManagedDirty;
                insp.deploy_mode = Some(SkillDeployMode::Copy);
                insp.reason = Some(format!("受管追踪清单损坏，无法校验本地改动: {err}"));
                if let Ok(sha) = resolve_tree(target_path) {
                    insp.current_tree_sha256 = Some(sha);
                }
                return Ok(insp);
            }
            Ok(Some(manifest)) if is_managed_by_qingya(&manifest.managed_by) => {
                insp.deploy_mode = Some(SkillDeployMode::Copy);
                insp.deployed_tree_sha256 = Some(manifest.deployed_sha256.clone());
                let slug_matches = manifest.skill_slug.is_empty() || manifest.skill_slug == slug;
                match resolve_tree(target_path) {
                    Ok(sha) => {
                        let is_clean = !manifest.deployed_sha256.is_empty()
                            && sha == manifest.deployed_sha256
                            && slug_matches;
                        insp.current_tree_sha256 = Some(sha);
                        insp.manifest = Some(manifest);
                        if is_clean {
                            insp.state = SkillTargetState::ManagedClean;
                        } else {
                            insp.state = SkillTargetState::ManagedDirty;
                            insp.reason = Some(
                                "检测到本地受管副本已被手工修改，与中心库版本不一致，已暂停覆盖"
                                    .to_owned(),
                            );
                        }
                    }
                    Err(err) => {
                        insp.manifest = Some(manifest);
                        insp.state = SkillTargetState::ManagedDirty;
                        insp.reason = Some(format!("校验受管副本内容失败: {err}"));
                    }
                }
                return Ok(insp);
            }
            Ok(_) => {
                insp.state = SkillTargetState::UnmanagedExternal;
                insp.deploy_mode = Some(SkillDeployMode::External);
                insp.reason = Some(
                    "该目录原本已存在且不由轻芽纳管（缺少受管追踪清单），为防止误覆盖本地文件已暂停写入"
                        .to_owned(),
                );
                if let Ok(sha) = resolve_tree(target_path) {
                    insp.current_tree_sha256 = Some(sha);
                }
                return Ok(insp);
            }
        }
    }

    // 4. 普通文件或其他对象占据目标路径 -> UnmanagedExternal
    insp.state = SkillTargetState::UnmanagedExternal;
    insp.deploy_mode = Some(SkillDeployMode::External);
    insp.reason = Some("目标路径已被非目录文件占据，已暂停写入".to_owned());
    Ok(insp)
}

// ---- 部署计划与执行 ----

#[derive(Debug, Clone)]
pub struct DeployRequest {
    pub skill_id: String,
    pub skill_slug: String,
    pub client_id: String,
    pub target_key: Option<String>,
    pub ref_id: Option<String>,
    pub skills_parent_dir: PathBuf,
    pub central_skill_dir: PathBuf,
    pub deploy_mode: SkillDeployMode,
    pub cross_boundary: bool,
    pub bundle_sha256: Option<String>,
    pub source_version: Option<String>,
    /// 仅允许在显式快照备份后的冲突覆盖流程中设为 `true`。
    pub force_overwrite: bool,
}

#[derive(Debug, Clone)]
pub struct DeployPlan {
    pub target_path: PathBuf,
    pub canonical_key: String,
    pub action: SkillApplyActionKind,
    pub desired_deploy_mode: SkillDeployMode,
    pub previous_state: SkillTargetState,
    pub central_tree_sha256: String,
    pub inspection: TargetInspection,
    pub conflict: Option<SkillConflict>,
    pub reason: String,
}

#[derive(Debug, Clone)]
pub struct DeployResult {
    pub target_path: PathBuf,
    pub canonical_key: String,
    pub action: SkillApplyActionKind,
    pub applied: bool,
    pub effective_mode: Option<SkillDeployMode>,
    pub previous_state: SkillTargetState,
    pub result_state: SkillTargetState,
    pub central_tree_sha256: String,
    pub shared_ref_count: usize,
    pub conflict: Option<SkillConflict>,
    pub reason: Option<String>,
}

/// 对单个技能投影执行只读三态对比，遇脏改或未托管目录返回冲突计划（Fail-Closed）。
pub fn plan_deploy(req: &DeployRequest, ledger: &OwnershipLedger) -> Result<DeployPlan, SkillError> {
    if !is_valid_skill_slug(&req.skill_slug) {
        return Err(SkillError::InvalidSpec(format!(
            "非法技能 slug: {:?}",
            req.skill_slug
        )));
    }
    if req.skills_parent_dir.as_os_str().is_empty() {
        return Err(SkillError::InvalidSpec("目标技能父目录为空".to_owned()));
    }
    if req.central_skill_dir.as_os_str().is_empty() {
        return Err(SkillError::InvalidSpec("中央库技能目录为空".to_owned()));
    }

    let central_hash = compute_tree_sha256(&req.central_skill_dir)?;
    let target_path = req.skills_parent_dir.join(&req.skill_slug);
    let ref_id = effective_ref_id(
        req.ref_id.as_deref(),
        &req.client_id,
        req.target_key.as_deref(),
    );
    let insp = inspect_target(&target_path, &req.central_skill_dir, ledger, &ref_id)?;
    let desired_mode = resolve_desired_deploy_mode(req.deploy_mode, req.cross_boundary);

    let (action, reason, conflict) = match insp.state {
        SkillTargetState::Absent => (
            SkillApplyActionKind::Create,
            "目标路径尚不存在，可直接部署".to_owned(),
            None,
        ),
        SkillTargetState::ManagedClean | SkillTargetState::SharedByOtherAgent => {
            let mode_matches = (desired_mode == SkillDeployMode::Copy
                && insp.deploy_mode == Some(SkillDeployMode::Copy))
                || (desired_mode != SkillDeployMode::Copy
                    && matches!(
                        insp.deploy_mode,
                        Some(SkillDeployMode::Symlink | SkillDeployMode::Junction)
                    ));
            if mode_matches
                && insp.current_tree_sha256.as_deref() == Some(central_hash.tree_sha256.as_str())
            {
                (
                    SkillApplyActionKind::Noop,
                    "已与中心库版本一致".to_owned(),
                    None,
                )
            } else {
                (
                    SkillApplyActionKind::Update,
                    "受管目标哈希或分发模式已变化，可安全更新".to_owned(),
                    None,
                )
            }
        }
        SkillTargetState::ManagedDirty => {
            let cf = build_skill_conflict(
                req,
                &target_path,
                SkillConflictKind::ManagedDirty,
                &insp,
                Some(&central_hash.tree_sha256),
            );
            (
                SkillApplyActionKind::Conflict,
                insp.reason.clone().unwrap_or_default(),
                Some(cf),
            )
        }
        SkillTargetState::UnmanagedExternal => {
            let cf = build_skill_conflict(
                req,
                &target_path,
                SkillConflictKind::UnmanagedExternal,
                &insp,
                Some(&central_hash.tree_sha256),
            );
            (
                SkillApplyActionKind::Conflict,
                insp.reason.clone().unwrap_or_default(),
                Some(cf),
            )
        }
    };

    Ok(DeployPlan {
        target_path,
        canonical_key: insp.canonical_key.clone(),
        action,
        desired_deploy_mode: desired_mode,
        previous_state: insp.state,
        central_tree_sha256: central_hash.tree_sha256,
        inspection: insp,
        conflict,
        reason,
    })
}

/// 按单技能投影策略落盘至代理目录（绝不软链父目录 `skills/`），严守 Fail-Closed 保护与引用计数登记。
pub fn apply_deploy(
    req: &DeployRequest,
    ledger: &mut OwnershipLedger,
) -> Result<DeployResult, SkillError> {
    let plan = plan_deploy(req, ledger)?;
    let ref_id = effective_ref_id(
        req.ref_id.as_deref(),
        &req.client_id,
        req.target_key.as_deref(),
    );

    if plan.action == SkillApplyActionKind::Conflict && !req.force_overwrite {
        return Ok(DeployResult {
            target_path: plan.target_path,
            canonical_key: plan.canonical_key.clone(),
            action: SkillApplyActionKind::Conflict,
            applied: false,
            effective_mode: None,
            previous_state: plan.previous_state,
            result_state: plan.previous_state,
            central_tree_sha256: plan.central_tree_sha256,
            shared_ref_count: ledger.active_ref_count(&plan.canonical_key),
            conflict: plan.conflict,
            reason: Some(plan.reason),
        });
    }

    let abs_central = fs::canonicalize(&req.central_skill_dir)
        .unwrap_or_else(|_| req.central_skill_dir.clone());
    let abs_central_str = abs_central.to_string_lossy().into_owned();

    if plan.action == SkillApplyActionKind::Noop {
        ledger.add_ref(
            &plan.canonical_key,
            OwnershipEntry {
                canonical_key: plan.canonical_key.clone(),
                target_path: plan.target_path.to_string_lossy().into_owned(),
                skill_id: req.skill_id.clone(),
                skill_slug: req.skill_slug.clone(),
                deploy_mode: plan
                    .inspection
                    .deploy_mode
                    .unwrap_or(plan.desired_deploy_mode),
                central_path: Some(abs_central_str),
                deployed_tree_sha256: Some(plan.central_tree_sha256.clone()),
                refs: Vec::new(),
                updated_at_ms: 0,
            },
            &ref_id,
        );
        return Ok(DeployResult {
            target_path: plan.target_path,
            canonical_key: plan.canonical_key.clone(),
            action: SkillApplyActionKind::Noop,
            applied: false,
            effective_mode: plan.inspection.deploy_mode,
            previous_state: plan.previous_state,
            result_state: SkillTargetState::ManagedClean,
            central_tree_sha256: plan.central_tree_sha256,
            shared_ref_count: ledger.active_ref_count(&plan.canonical_key),
            conflict: None,
            reason: Some(plan.reason),
        });
    }

    // 始终确保代理的 skills/ 父目录为真实目录，绝不软链父目录。
    fs::create_dir_all(&req.skills_parent_dir)?;

    let fallback_chain = deploy_fallback_chain(req.deploy_mode, host_os_name(), req.cross_boundary);
    let mut effective_mode: Option<SkillDeployMode> = None;
    let mut last_err: Option<SkillError> = None;

    for candidate_mode in fallback_chain {
        match candidate_mode {
            SkillDeployMode::Symlink => match deploy_as_symlink(&abs_central, &plan.target_path) {
                Ok(()) => {
                    effective_mode = Some(SkillDeployMode::Symlink);
                    break;
                }
                Err(err) => {
                    if req.deploy_mode == SkillDeployMode::Symlink {
                        return Err(err);
                    }
                    last_err = Some(err);
                }
            },
            SkillDeployMode::Junction => match deploy_as_junction(&abs_central, &plan.target_path) {
                Ok(()) => {
                    effective_mode = Some(SkillDeployMode::Junction);
                    break;
                }
                Err(err) => {
                    last_err = Some(err);
                }
            },
            SkillDeployMode::Copy | SkillDeployMode::Auto | SkillDeployMode::External => {
                let manifest = TrackedCopyManifest {
                    managed_by: SKILL_MANAGED_BY_IDENTIFIER.to_owned(),
                    schema_version: 1,
                    skill_id: req.skill_id.clone(),
                    skill_slug: req.skill_slug.clone(),
                    deployed_sha256: plan.central_tree_sha256.clone(),
                    bundle_sha256: req.bundle_sha256.clone(),
                    source_version: req.source_version.clone(),
                    client_id: Some(req.client_id.clone()),
                    deploy_mode: Some(SkillDeployMode::Copy),
                    central_path: Some(abs_central_str.clone()),
                    deployed_at_ms: now_epoch_ms(),
                };
                deploy_as_tracked_copy(&abs_central, &plan.target_path, manifest)?;
                effective_mode = Some(SkillDeployMode::Copy);
                break;
            }
        }
    }

    // Unix Auto 下若软链因权限/文件系统限制失败，自动降级为受管副本。
    let final_mode = match effective_mode {
        Some(m) => m,
        None => {
            if req.deploy_mode == SkillDeployMode::Auto {
                let manifest = TrackedCopyManifest {
                    managed_by: SKILL_MANAGED_BY_IDENTIFIER.to_owned(),
                    schema_version: 1,
                    skill_id: req.skill_id.clone(),
                    skill_slug: req.skill_slug.clone(),
                    deployed_sha256: plan.central_tree_sha256.clone(),
                    bundle_sha256: req.bundle_sha256.clone(),
                    source_version: req.source_version.clone(),
                    client_id: Some(req.client_id.clone()),
                    deploy_mode: Some(SkillDeployMode::Copy),
                    central_path: Some(abs_central_str.clone()),
                    deployed_at_ms: now_epoch_ms(),
                };
                deploy_as_tracked_copy(&abs_central, &plan.target_path, manifest)?;
                SkillDeployMode::Copy
            } else {
                return Err(last_err.unwrap_or_else(|| {
                    SkillError::InvalidSpec("无法执行目标投影部署".to_owned())
                }));
            }
        }
    };

    let canon_key = canonical_target_key(&req.skills_parent_dir, &req.skill_slug);
    ledger.add_ref(
        &canon_key,
        OwnershipEntry {
            canonical_key: canon_key.clone(),
            target_path: plan.target_path.to_string_lossy().into_owned(),
            skill_id: req.skill_id.clone(),
            skill_slug: req.skill_slug.clone(),
            deploy_mode: final_mode,
            central_path: Some(abs_central_str),
            deployed_tree_sha256: Some(plan.central_tree_sha256.clone()),
            refs: Vec::new(),
            updated_at_ms: 0,
        },
        &ref_id,
    );

    let action = if plan.action == SkillApplyActionKind::Conflict && req.force_overwrite {
        SkillApplyActionKind::Update
    } else {
        plan.action
    };

    Ok(DeployResult {
        target_path: plan.target_path,
        canonical_key: canon_key.clone(),
        action,
        applied: true,
        effective_mode: Some(final_mode),
        previous_state: plan.previous_state,
        result_state: SkillTargetState::ManagedClean,
        central_tree_sha256: plan.central_tree_sha256,
        shared_ref_count: ledger.active_ref_count(&canon_key),
        conflict: None,
        reason: None,
    })
}

// ---- 移除计划与引用计数仲裁 ----

#[derive(Debug, Clone)]
pub struct RemoveRequest {
    pub skill_id: String,
    pub skill_slug: String,
    pub client_id: String,
    pub target_key: Option<String>,
    pub ref_id: Option<String>,
    pub skills_parent_dir: PathBuf,
    pub central_skill_dir: PathBuf,
    pub force_remove: bool,
}

#[derive(Debug, Clone)]
pub struct RemovePlan {
    pub target_path: PathBuf,
    pub canonical_key: String,
    pub action: SkillApplyActionKind,
    pub previous_state: SkillTargetState,
    pub other_refs: Vec<String>,
    pub inspection: Option<TargetInspection>,
    pub conflict: Option<SkillConflict>,
    pub reason: String,
}

#[derive(Debug, Clone)]
pub struct RemoveResult {
    pub target_path: PathBuf,
    pub canonical_key: String,
    pub action: SkillApplyActionKind,
    pub removed_from_fs: bool,
    pub previous_state: SkillTargetState,
    pub result_state: SkillTargetState,
    pub remaining_refs: Vec<String>,
    pub shared_ref_count: usize,
    pub conflict: Option<SkillConflict>,
    pub reason: Option<String>,
}

/// 移除前执行共享目录引用计数仲裁与 Fail-Closed 保护检查。
pub fn plan_remove(req: &RemoveRequest, ledger: &OwnershipLedger) -> Result<RemovePlan, SkillError> {
    if !is_valid_skill_slug(&req.skill_slug) {
        return Err(SkillError::InvalidSpec(format!(
            "非法技能 slug: {:?}",
            req.skill_slug
        )));
    }
    let target_path = req.skills_parent_dir.join(&req.skill_slug);
    let canon_key = canonical_target_key(&req.skills_parent_dir, &req.skill_slug);
    let ref_id = effective_ref_id(
        req.ref_id.as_deref(),
        &req.client_id,
        req.target_key.as_deref(),
    );

    // 共享物理目录仲裁：只要还有其他代理在引用该物理路径，仅扣减引用计数，绝不删除磁盘目录！
    let others = ledger.other_refs(&canon_key, &ref_id);
    if !others.is_empty() {
        return Ok(RemovePlan {
            target_path,
            canonical_key: canon_key,
            action: SkillApplyActionKind::DecrementRef,
            previous_state: SkillTargetState::SharedByOtherAgent,
            reason: format!(
                "物理目录仍被其他 {} 个代理引用（{}），仅扣减引用计数",
                others.len(),
                others.join("、")
            ),
            other_refs: others,
            inspection: None,
            conflict: None,
        });
    }

    let insp = inspect_target(&target_path, &req.central_skill_dir, ledger, &ref_id)?;
    let (action, reason, conflict) = match insp.state {
        SkillTargetState::Absent => (
            SkillApplyActionKind::Noop,
            "目标路径已不存在".to_owned(),
            None,
        ),
        SkillTargetState::ManagedClean | SkillTargetState::SharedByOtherAgent => (
            SkillApplyActionKind::Remove,
            "已无其他代理引用且目录状态干净，可安全移除".to_owned(),
            None,
        ),
        SkillTargetState::ManagedDirty => {
            let cf = build_remove_conflict(req, &target_path, SkillConflictKind::ManagedDirty, &insp);
            (
                SkillApplyActionKind::Conflict,
                insp.reason.clone().unwrap_or_default(),
                Some(cf),
            )
        }
        SkillTargetState::UnmanagedExternal => {
            let cf = build_remove_conflict(
                req,
                &target_path,
                SkillConflictKind::UnmanagedExternal,
                &insp,
            );
            (
                SkillApplyActionKind::Conflict,
                insp.reason.clone().unwrap_or_default(),
                Some(cf),
            )
        }
    };

    Ok(RemovePlan {
        target_path,
        canonical_key: canon_key,
        action,
        previous_state: insp.state,
        other_refs: Vec::new(),
        inspection: Some(insp),
        conflict,
        reason,
    })
}

/// 执行技能移除：共享目录仍有其他引用时仅扣减引用，否则按 Fail-Closed 原则安全移除受管目标。
pub fn apply_remove(
    req: &RemoveRequest,
    ledger: &mut OwnershipLedger,
) -> Result<RemoveResult, SkillError> {
    let plan = plan_remove(req, ledger)?;
    let ref_id = effective_ref_id(
        req.ref_id.as_deref(),
        &req.client_id,
        req.target_key.as_deref(),
    );

    match plan.action {
        SkillApplyActionKind::DecrementRef => {
            let (remaining, _) = ledger.decrement_ref(&plan.canonical_key, &ref_id);
            let shared_ref_count = remaining.len();
            return Ok(RemoveResult {
                target_path: plan.target_path,
                canonical_key: plan.canonical_key,
                action: SkillApplyActionKind::DecrementRef,
                removed_from_fs: false,
                previous_state: SkillTargetState::SharedByOtherAgent,
                result_state: SkillTargetState::SharedByOtherAgent,
                remaining_refs: remaining,
                shared_ref_count,
                conflict: None,
                reason: Some(plan.reason),
            });
        }
        SkillApplyActionKind::Noop => {
            let (remaining, _) = ledger.decrement_ref(&plan.canonical_key, &ref_id);
            let shared_ref_count = remaining.len();
            return Ok(RemoveResult {
                target_path: plan.target_path,
                canonical_key: plan.canonical_key,
                action: SkillApplyActionKind::Noop,
                removed_from_fs: false,
                previous_state: SkillTargetState::Absent,
                result_state: SkillTargetState::Absent,
                remaining_refs: remaining,
                shared_ref_count,
                conflict: None,
                reason: Some(plan.reason),
            });
        }
        SkillApplyActionKind::Conflict
            if !req.force_remove
                || plan.previous_state == SkillTargetState::UnmanagedExternal =>
        {
            return Ok(RemoveResult {
                target_path: plan.target_path,
                canonical_key: plan.canonical_key.clone(),
                action: SkillApplyActionKind::Conflict,
                removed_from_fs: false,
                previous_state: plan.previous_state,
                result_state: plan.previous_state,
                remaining_refs: ledger.refs_for(&plan.canonical_key),
                shared_ref_count: ledger.active_ref_count(&plan.canonical_key),
                conflict: plan.conflict,
                reason: Some(plan.reason),
            });
        }
        _ => {}
    }

    remove_path_entry(&plan.target_path)?;
    let (remaining, _) = ledger.decrement_ref(&plan.canonical_key, &ref_id);
    let shared_ref_count = remaining.len();
    Ok(RemoveResult {
        target_path: plan.target_path,
        canonical_key: plan.canonical_key,
        action: SkillApplyActionKind::Remove,
        removed_from_fs: true,
        previous_state: plan.previous_state,
        result_state: SkillTargetState::Absent,
        remaining_refs: remaining,
        shared_ref_count,
        conflict: None,
        reason: None,
    })
}

// ---- Fail-Closed 三选一冲突解决（保留本地 / 回写中心库 / 备份快照后以中心为准覆盖） ----

pub type ConflictSnapshotCallback<'a> = &'a mut dyn FnMut(&Path) -> Result<String, SkillError>;

pub struct ResolveConflictRequest<'a> {
    pub action: SkillConflictAction,
    pub skill_id: String,
    pub skill_slug: String,
    pub client_id: String,
    pub target_key: Option<String>,
    pub ref_id: Option<String>,
    pub skills_parent_dir: PathBuf,
    pub central_skill_dir: PathBuf,
    pub deploy_mode: SkillDeployMode,
    pub cross_boundary: bool,
    pub bundle_sha256: Option<String>,
    pub source_version: Option<String>,
    /// `SnapshotAndOverwrite` 覆盖前必须提供快照回调；回调失败时严格中止覆盖。
    pub snapshot_fn: Option<ConflictSnapshotCallback<'a>>,
}

#[derive(Debug, Clone)]
pub struct ResolveConflictOutcome {
    pub action: SkillConflictAction,
    pub target_path: PathBuf,
    pub result_state: SkillTargetState,
    pub snapshot_id: Option<String>,
    pub adopted_tree_sha256: Option<String>,
    pub audit: Option<SkillAuditSummary>,
    pub deploy_result: Option<DeployResult>,
}

/// 执行三选一冲突解决：
/// 1. `KeepLocal`：保留本地内容，仅移除当前代理账本引用（无其他引用时清理 `.agent-status-skill.json`）；
/// 2. `AdoptToHub`：计算本地 `TreeSHA256` 并审计后原子同步至中央库，收敛回 `ManagedClean`；
/// 3. `SnapshotAndOverwrite`：强制先创建快照（失败则中止），再以中央库版本原子覆盖目标。
pub fn resolve_conflict(
    req: ResolveConflictRequest<'_>,
    ledger: &mut OwnershipLedger,
) -> Result<ResolveConflictOutcome, SkillError> {
    if !is_valid_skill_slug(&req.skill_slug) {
        return Err(SkillError::InvalidSpec(format!(
            "非法技能 slug: {:?}",
            req.skill_slug
        )));
    }
    let target_path = req.skills_parent_dir.join(&req.skill_slug);
    let canon_key = canonical_target_key(&req.skills_parent_dir, &req.skill_slug);
    let ref_id = effective_ref_id(
        req.ref_id.as_deref(),
        &req.client_id,
        req.target_key.as_deref(),
    );

    match req.action {
        SkillConflictAction::KeepLocal => {
            let (remaining, _) = ledger.decrement_ref(&canon_key, &ref_id);
            if remaining.is_empty() {
                if let Ok(lmeta) = fs::symlink_metadata(&target_path) {
                    if lmeta.is_dir() && !lmeta.file_type().is_symlink() {
                        for fname in [
                            SKILL_TRACKED_MANIFEST_FILENAME,
                            SKILL_QINGYA_MANIFEST_FILENAME,
                        ] {
                            let mp = target_path.join(fname);
                            if mp.exists() {
                                if let Err(err) = fs::remove_file(&mp) {
                                    tracing::debug!(path = %mp.display(), error = %err, "清理受管清单文件失败");
                                }
                            }
                        }
                    }
                }
            }
            Ok(ResolveConflictOutcome {
                action: SkillConflictAction::KeepLocal,
                target_path,
                result_state: SkillTargetState::UnmanagedExternal,
                snapshot_id: None,
                adopted_tree_sha256: None,
                audit: None,
                deploy_result: None,
            })
        }

        SkillConflictAction::AdoptToHub => {
            if req.central_skill_dir.as_os_str().is_empty() {
                return Err(SkillError::InvalidSpec(
                    "AdoptToHub 需要有效的中央库技能路径".to_owned(),
                ));
            }
            let local_hash = compute_tree_sha256(&target_path)?;
            let audit_summary = audit_dir(&target_path)?;

            if !same_canonical_path(&target_path, &req.central_skill_dir) {
                replace_dir_atomically(&target_path, &req.central_skill_dir, None)?;
            }

            let abs_central = fs::canonicalize(&req.central_skill_dir)
                .unwrap_or_else(|_| req.central_skill_dir.clone());
            let abs_central_str = abs_central.to_string_lossy().into_owned();
            let desired_mode = resolve_desired_deploy_mode(req.deploy_mode, req.cross_boundary);
            let mut deploy_mode = SkillDeployMode::Copy;

            if let Ok(lmeta) = fs::symlink_metadata(&target_path) {
                if lmeta.file_type().is_symlink() {
                    let link_target = fs::read_link(&target_path)
                        .ok()
                        .map(|p| p.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let already_linked = symlink_points_to_central(
                        &target_path,
                        &link_target,
                        &abs_central,
                        ledger,
                        &canon_key,
                    );
                    if desired_mode == SkillDeployMode::Copy {
                        deploy_as_tracked_copy(
                            &abs_central,
                            &target_path,
                            TrackedCopyManifest {
                                managed_by: SKILL_MANAGED_BY_IDENTIFIER.to_owned(),
                                schema_version: 1,
                                skill_id: req.skill_id.clone(),
                                skill_slug: req.skill_slug.clone(),
                                deployed_sha256: local_hash.tree_sha256.clone(),
                                bundle_sha256: None,
                                source_version: Some("local-adopted".to_owned()),
                                client_id: Some(req.client_id.clone()),
                                deploy_mode: Some(SkillDeployMode::Copy),
                                central_path: Some(abs_central_str.clone()),
                                deployed_at_ms: now_epoch_ms(),
                            },
                        )?;
                        deploy_mode = SkillDeployMode::Copy;
                    } else if already_linked
                        || deploy_as_symlink(&abs_central, &target_path).is_ok()
                    {
                        deploy_mode = SkillDeployMode::Symlink;
                    } else {
                        deploy_as_tracked_copy(
                            &abs_central,
                            &target_path,
                            TrackedCopyManifest {
                                managed_by: SKILL_MANAGED_BY_IDENTIFIER.to_owned(),
                                schema_version: 1,
                                skill_id: req.skill_id.clone(),
                                skill_slug: req.skill_slug.clone(),
                                deployed_sha256: local_hash.tree_sha256.clone(),
                                bundle_sha256: None,
                                source_version: Some("local-adopted".to_owned()),
                                client_id: Some(req.client_id.clone()),
                                deploy_mode: Some(SkillDeployMode::Copy),
                                central_path: Some(abs_central_str.clone()),
                                deployed_at_ms: now_epoch_ms(),
                            },
                        )?;
                        deploy_mode = SkillDeployMode::Copy;
                    }
                } else {
                    write_tracked_manifest(
                        &target_path,
                        TrackedCopyManifest {
                            managed_by: SKILL_MANAGED_BY_IDENTIFIER.to_owned(),
                            schema_version: 1,
                            skill_id: req.skill_id.clone(),
                            skill_slug: req.skill_slug.clone(),
                            deployed_sha256: local_hash.tree_sha256.clone(),
                            bundle_sha256: None,
                            source_version: Some("local-adopted".to_owned()),
                            client_id: Some(req.client_id.clone()),
                            deploy_mode: Some(SkillDeployMode::Copy),
                            central_path: Some(abs_central_str.clone()),
                            deployed_at_ms: now_epoch_ms(),
                        },
                    )?;
                }
            }

            ledger.add_ref(
                &canon_key,
                OwnershipEntry {
                    canonical_key: canon_key.clone(),
                    target_path: target_path.to_string_lossy().into_owned(),
                    skill_id: req.skill_id,
                    skill_slug: req.skill_slug,
                    deploy_mode,
                    central_path: Some(abs_central_str),
                    deployed_tree_sha256: Some(local_hash.tree_sha256.clone()),
                    refs: Vec::new(),
                    updated_at_ms: 0,
                },
                &ref_id,
            );

            Ok(ResolveConflictOutcome {
                action: SkillConflictAction::AdoptToHub,
                target_path,
                result_state: SkillTargetState::ManagedClean,
                snapshot_id: None,
                adopted_tree_sha256: Some(local_hash.tree_sha256),
                audit: Some(audit_summary),
                deploy_result: None,
            })
        }

        SkillConflictAction::SnapshotAndOverwrite => {
            // 覆盖冲突目标前必须先完成快照备份；任何快照失败立即中止覆盖。
            let mut snapshot_id = None;
            if fs::symlink_metadata(&target_path).is_ok() {
                let Some(snap_cb) = req.snapshot_fn else {
                    return Err(SkillError::TargetConflict(
                        "覆盖冲突目标前必须提供快照备份回调".to_owned(),
                    ));
                };
                snapshot_id = Some(snap_cb(&target_path)?);
            }

            let dep_res = apply_deploy(
                &DeployRequest {
                    skill_id: req.skill_id,
                    skill_slug: req.skill_slug,
                    client_id: req.client_id,
                    target_key: req.target_key,
                    ref_id: Some(ref_id),
                    skills_parent_dir: req.skills_parent_dir,
                    central_skill_dir: req.central_skill_dir,
                    deploy_mode: req.deploy_mode,
                    cross_boundary: req.cross_boundary,
                    bundle_sha256: req.bundle_sha256,
                    source_version: req.source_version,
                    force_overwrite: true,
                },
                ledger,
            )?;

            Ok(ResolveConflictOutcome {
                action: SkillConflictAction::SnapshotAndOverwrite,
                target_path,
                result_state: dep_res.result_state,
                snapshot_id,
                adopted_tree_sha256: None,
                audit: None,
                deploy_result: Some(dep_res),
            })
        }
    }
}

// ---- 内部落盘与原子替换辅助 ----

fn resolve_desired_deploy_mode(mode: SkillDeployMode, cross_boundary: bool) -> SkillDeployMode {
    if cross_boundary {
        return SkillDeployMode::Copy;
    }
    match mode {
        SkillDeployMode::Copy => SkillDeployMode::Copy,
        SkillDeployMode::Symlink
        | SkillDeployMode::Junction
        | SkillDeployMode::Auto
        | SkillDeployMode::External => SkillDeployMode::Symlink,
    }
}

fn effective_ref_id(ref_id: Option<&str>, client_id: &str, target_key: Option<&str>) -> String {
    if let Some(s) = ref_id.map(str::trim).filter(|s| !s.is_empty()) {
        return s.to_owned();
    }
    if let Some(tk) = target_key.map(str::trim).filter(|s| !s.is_empty()) {
        return format!("{}:{tk}", client_id.trim());
    }
    client_id.trim().to_owned()
}

fn conflict_kind_str(kind: SkillConflictKind) -> &'static str {
    match kind {
        SkillConflictKind::ManagedDirty => "managed_dirty",
        SkillConflictKind::UnmanagedExternal => "unmanaged_external",
        SkillConflictKind::BrokenTarget => "broken_target",
        SkillConflictKind::HashMismatch => "hash_mismatch",
    }
}

fn build_skill_conflict(
    req: &DeployRequest,
    target_path: &Path,
    kind: SkillConflictKind,
    insp: &TargetInspection,
    expected_sha: Option<&str>,
) -> SkillConflict {
    let cid_part = effective_ref_id(None, &req.client_id, req.target_key.as_deref());
    SkillConflict {
        id: format!("{cid_part}:{}:{}", req.skill_slug, conflict_kind_str(kind)),
        skill_id: (!req.skill_id.is_empty()).then(|| req.skill_id.clone()),
        skill_slug: req.skill_slug.clone(),
        machine_id: None,
        client_id: req.client_id.clone(),
        target_key: req.target_key.clone(),
        target_path: target_path.to_string_lossy().into_owned(),
        kind,
        state: insp.state,
        expected_tree_sha256: expected_sha.map(str::to_owned),
        deployed_tree_sha256: insp.deployed_tree_sha256.clone(),
        local_tree_sha256: insp.current_tree_sha256.clone(),
        message: insp.reason.clone(),
        detected_at_ms: now_epoch_ms(),
    }
}

fn build_remove_conflict(
    req: &RemoveRequest,
    target_path: &Path,
    kind: SkillConflictKind,
    insp: &TargetInspection,
) -> SkillConflict {
    let cid_part = effective_ref_id(None, &req.client_id, req.target_key.as_deref());
    SkillConflict {
        id: format!("{cid_part}:{}:{}", req.skill_slug, conflict_kind_str(kind)),
        skill_id: (!req.skill_id.is_empty()).then(|| req.skill_id.clone()),
        skill_slug: req.skill_slug.clone(),
        machine_id: None,
        client_id: req.client_id.clone(),
        target_key: req.target_key.clone(),
        target_path: target_path.to_string_lossy().into_owned(),
        kind,
        state: insp.state,
        expected_tree_sha256: None,
        deployed_tree_sha256: insp.deployed_tree_sha256.clone(),
        local_tree_sha256: insp.current_tree_sha256.clone(),
        message: insp.reason.clone(),
        detected_at_ms: now_epoch_ms(),
    }
}

fn symlink_points_to_central(
    target_path: &Path,
    link_target: &str,
    central_skill_dir: &Path,
    ledger: &OwnershipLedger,
    canon_key: &str,
) -> bool {
    if !central_skill_dir.as_os_str().is_empty() {
        if let Ok(resolved) = fs::canonicalize(target_path) {
            if same_canonical_path(&resolved, central_skill_dir) {
                return true;
            }
        }
        let abs_link = resolve_link_abs(target_path, link_target);
        if same_canonical_path(&abs_link, central_skill_dir) {
            return true;
        }
    }
    if let Some(entry) = ledger.entries.get(canon_key) {
        if let Some(ref central) = entry.central_path {
            let central_p = Path::new(central);
            if let Ok(resolved) = fs::canonicalize(target_path) {
                if same_canonical_path(&resolved, central_p) {
                    return true;
                }
            }
            let abs_link = resolve_link_abs(target_path, link_target);
            if same_canonical_path(&abs_link, central_p) {
                return true;
            }
        }
    }
    false
}

fn resolve_link_abs(target_path: &Path, link_target: &str) -> PathBuf {
    let p = Path::new(link_target);
    if p.is_absolute() {
        p.to_path_buf()
    } else if let Some(parent) = target_path.parent() {
        parent.join(p)
    } else {
        p.to_path_buf()
    }
}

fn same_canonical_path(a: &Path, b: &Path) -> bool {
    if a.as_os_str().is_empty() || b.as_os_str().is_empty() {
        return false;
    }
    if let (Ok(ra), Ok(rb)) = (fs::canonicalize(a), fs::canonicalize(b)) {
        return ra == rb;
    }
    a == b
}

fn deploy_as_symlink(abs_central: &Path, target_path: &Path) -> Result<(), SkillError> {
    let parent = target_path
        .parent()
        .ok_or_else(|| SkillError::InvalidSpec("符号链接目标缺少父目录".to_owned()))?;
    let staged = parent.join(format!(".skill-link-{}", random_hex(6)));
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(abs_central, &staged)?;
    }
    #[cfg(windows)]
    {
        std::os::windows::fs::symlink_dir(abs_central, &staged)?;
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (abs_central, &staged);
        return Err(SkillError::InvalidSpec("当前平台不支持符号链接".to_owned()));
    }
    if let Err(err) = swap_path_atomically(&staged, target_path) {
        if let Err(rm_err) = remove_path_entry(&staged) {
            tracing::debug!(path = %staged.display(), error = %rm_err, "清理暂存符号链接失败");
        }
        return Err(err);
    }
    Ok(())
}

fn deploy_as_junction(abs_central: &Path, target_path: &Path) -> Result<(), SkillError> {
    #[cfg(windows)]
    {
        let src_s = abs_central.to_string_lossy();
        let parent = target_path
            .parent()
            .ok_or_else(|| SkillError::InvalidSpec("目录联接目标缺少父目录".to_owned()))?;
        let staged = parent.join(format!(".skill-junc-{}", random_hex(6)));
        let dst_s = staged.to_string_lossy();
        if src_s.contains(['"', '\r', '\n', '\0']) || dst_s.contains(['"', '\r', '\n', '\0']) {
            return Err(SkillError::InvalidSpec("目录联接路径包含非法字符".to_owned()));
        }
        let status = std::process::Command::new("cmd")
            .args(["/C", "mklink", "/J", dst_s.as_ref(), src_s.as_ref()])
            .status()?;
        if !status.success() {
            if let Err(rm_err) = remove_path_entry(&staged) {
                tracing::debug!(path = %staged.display(), error = %rm_err, "清理暂存目录联接失败");
            }
            return Err(SkillError::InvalidSpec("创建 Windows NTFS 目录联接失败".to_owned()));
        }
        if let Err(err) = swap_path_atomically(&staged, target_path) {
            if let Err(rm_err) = remove_path_entry(&staged) {
                tracing::debug!(path = %staged.display(), error = %rm_err, "清理暂存目录联接失败");
            }
            return Err(err);
        }
        Ok(())
    }
    #[cfg(not(windows))]
    {
        let _ = (abs_central, target_path);
        Err(SkillError::InvalidSpec(
            "NTFS 目录联接仅在 Windows 平台可用".to_owned(),
        ))
    }
}

fn deploy_as_tracked_copy(
    src_dir: &Path,
    target_path: &Path,
    manifest: TrackedCopyManifest,
) -> Result<(), SkillError> {
    replace_dir_atomically(src_dir, target_path, Some(&manifest))
}

/// 将 `src_dir` 的受管内容先完整复制到同父目录临时目录，再原子替换 `target_path`。
pub fn replace_dir_atomically(
    src_dir: &Path,
    target_path: &Path,
    manifest: Option<&TrackedCopyManifest>,
) -> Result<(), SkillError> {
    let parent = target_path
        .parent()
        .ok_or_else(|| SkillError::InvalidSpec("原子替换目标缺少父目录".to_owned()))?;
    fs::create_dir_all(parent)?;
    let stage_dir = parent.join(format!(".skill-stage-{}", random_hex(6)));
    fs::create_dir_all(&stage_dir)?;

    let copy_res = (|| -> Result<(), SkillError> {
        copy_skill_tree(src_dir, &stage_dir)?;
        if let Some(m) = manifest {
            write_tracked_manifest(&stage_dir, m.clone())?;
        }
        swap_path_atomically(&stage_dir, target_path)?;
        Ok(())
    })();

    if let Err(err) = copy_res {
        if stage_dir.exists() {
            if let Err(rm_err) = fs::remove_dir_all(&stage_dir) {
                tracing::debug!(path = %stage_dir.display(), error = %rm_err, "清理暂存目录失败");
            }
        }
        return Err(err);
    }
    Ok(())
}

/// 复制受管技能目录树（跳过 `.git`/`__pycache__`/`.DS_Store`/清单文件，阻断逃逸符号链接与环）。
pub fn copy_skill_tree(src_dir: &Path, dst_dir: &Path) -> Result<(), SkillError> {
    let real_src = fs::canonicalize(src_dir)?;
    let mut visited_dirs: HashSet<PathBuf> = HashSet::with_capacity(8);
    visited_dirs.insert(real_src.clone());
    copy_skill_tree_walk(&real_src, &real_src, dst_dir, &mut visited_dirs)
}

fn copy_skill_tree_walk(
    real_src: &Path,
    cur_src: &Path,
    cur_dst: &Path,
    visited_dirs: &mut HashSet<PathBuf>,
) -> Result<(), SkillError> {
    let entries = fs::read_dir(cur_src)?;
    for entry_res in entries {
        let ent = entry_res?;
        let name_os = ent.file_name();
        let name = name_os.to_string_lossy();
        if should_exclude_entry_name(&name) {
            continue;
        }
        let s_path = cur_src.join(&name_os);
        let d_path = cur_dst.join(&name_os);
        let lmeta = fs::symlink_metadata(&s_path)?;

        let (eff_src, eff_meta) = if is_symlink_or_reparse(&lmeta) {
            let resolved = fs::canonicalize(&s_path).map_err(|err| {
                SkillError::ArchiveUnsafe(format!("复制源包含损坏符号链接 ({name}): {err}"))
            })?;
            if !is_path_within_root(real_src, &resolved) {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "复制源符号链接逃逸根目录: {name}"
                )));
            }
            let rmeta = fs::metadata(&resolved)?;
            (resolved, rmeta)
        } else {
            (s_path, lmeta)
        };

        if eff_meta.is_dir() {
            let canon_dir = fs::canonicalize(&eff_src)?;
            if !visited_dirs.insert(canon_dir) {
                continue;
            }
            fs::create_dir_all(&d_path)?;
            copy_skill_tree_walk(real_src, &eff_src, &d_path, visited_dirs)?;
            continue;
        }
        if !eff_meta.is_file() {
            continue;
        }

        let data = fs::read(&eff_src)?;
        fs::write(&d_path, &data)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = if metadata_is_executable(&eff_meta) {
                0o755
            } else {
                0o644
            };
            if let Err(err) = fs::set_permissions(&d_path, fs::Permissions::from_mode(mode)) {
                tracing::debug!(path = %d_path.display(), error = %err, "复制技能文件设置权限失败");
            }
        }
    }
    Ok(())
}
