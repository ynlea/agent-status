//! 滚动 10 份技能目标快照存储（`preserve_id` 防自淘汰、`TargetWhitelist` containment 校验、CAS 校验与原子切换回滚）。

use std::fs;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use chrono::Utc;
use core_types::skill::{SkillSnapshotKind, SKILL_MAX_SNAPSHOTS_PER_MACHINE};
use foldhash::{HashSet, HashSetExt};
use serde::{Deserialize, Serialize};

use crate::clients::env::{
    central_snapshots_dir, has_parent_traversal, normalize_compare_path, normalize_slash_path,
    resolve_central_skills_dir, SkillEnv,
};
use crate::clients::path_safety::{
    acquire_path_lock, ensure_strictly_inside, resolve_symlink_target,
    resolve_whitelisted_skill_path, validate_contained_path, validate_skill_rel_path,
};
use crate::clients::presets::{
    lookup_spec, resolve_client_id, ProjectBinding, SkillTargetRoot, TargetScope,
};
#[cfg(unix)]
use crate::hash::safe_unix_file_mode;
use crate::hash::{
    compute_tree_sha256, has_windows_drive_prefix, is_symlink_or_reparse, now_epoch_ms, random_hex,
};
use crate::SkillError;

pub const SNAPSHOT_MAX_FILES: usize = 500;
pub const SNAPSHOT_MAX_TOTAL_BYTES: i64 = 64 << 20;
const SNAPSHOT_INDEX_MAX_BYTES: u64 = 4 << 20;

/// 持久化于 `snapshots/index.json` 的单条滚动快照记录。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SkillSnapshotRecord {
    pub id: String,
    pub client_id: String,
    pub skill_name: String,
    pub scope: TargetScope,
    pub root_path: String,
    pub target_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backup_rel_dir: Option<String>,
    pub existed_before: bool,
    #[serde(default)]
    pub was_symlink: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symlink_target: Option<String>,
    pub file_count: usize,
    pub total_bytes: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub kind: SkillSnapshotKind,
    pub created_at_ms: i64,
}

/// 创建快照请求参数。
#[derive(Debug, Clone)]
pub struct SnapshotRequest {
    pub client_id: String,
    pub root_path: String,
    pub skill_name: String,
    pub reason: String,
    pub kind: SkillSnapshotKind,
    pub projects: Vec<ProjectBinding>,
}

/// 快照恢复选项。
#[derive(Debug, Clone, Default)]
pub struct RestoreSnapshotOptions {
    pub skip_pre_restore_backup: bool,
    pub expected_tree_sha256: Option<String>,
    pub projects: Vec<ProjectBinding>,
}

/// 快照恢复结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RestoreSnapshotOutcome {
    pub restored_id: String,
    pub client_id: String,
    pub skill_name: String,
    pub target_path: String,
    pub removed_target: bool,
    pub already_matched: bool,
    pub pre_restore_snapshot_id: Option<String>,
    pub restored_tree_sha256: Option<String>,
}

static SNAPSHOT_INDEX_MU: OnceLock<Mutex<()>> = OnceLock::new();

fn lock_snapshot_index() -> std::sync::MutexGuard<'static, ()> {
    let mu = SNAPSHOT_INDEX_MU.get_or_init(|| Mutex::new(()));
    match mu.lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    }
}

fn snapshot_index_path(snapshot_dir: &Path) -> PathBuf {
    snapshot_dir.join("index.json")
}

/// 校验快照相对路径安全且经 `canonicalize` 后严格位于 `snapshot_dir` 内。
pub fn resolve_safe_snapshot_path(snapshot_dir: &Path, rel_path: &str) -> Result<PathBuf, SkillError> {
    if snapshot_dir.as_os_str().is_empty() {
        return Err(SkillError::ArchiveUnsafe("快照根目录为空".to_owned()));
    }
    let rel = rel_path.trim();
    if rel.is_empty() || rel.contains('\0') {
        return Err(SkillError::ArchiveUnsafe("快照相对路径为空或含非法字符".to_owned()));
    }
    if Path::new(rel).is_absolute()
        || rel.starts_with('/')
        || rel.starts_with('\\')
        || has_windows_drive_prefix(rel)
    {
        return Err(SkillError::ArchiveUnsafe(format!(
            "快照备份路径不能为绝对或盘符路径: {rel:?}"
        )));
    }
    if has_parent_traversal(rel) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "快照备份路径包含父级目录穿越: {rel:?}"
        )));
    }
    let mut candidate = snapshot_dir.to_path_buf();
    for seg in rel.replace('\\', "/").split('/') {
        if !seg.is_empty() && seg != "." {
            candidate.push(seg);
        }
    }
    validate_contained_path(snapshot_dir, &candidate)
}

fn load_snapshot_index_locked(snapshot_dir: &Path) -> Result<Vec<SkillSnapshotRecord>, SkillError> {
    let idx_path = snapshot_index_path(snapshot_dir);
    let file = match fs::File::open(&idx_path) {
        Ok(f) => f,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(err) => return Err(SkillError::Io(err)),
    };
    let mut buf = Vec::new();
    file.take(SNAPSHOT_INDEX_MAX_BYTES + 1)
        .read_to_end(&mut buf)?;
    if u64::try_from(buf.len()).unwrap_or(u64::MAX) > SNAPSHOT_INDEX_MAX_BYTES {
        return Err(SkillError::ArchiveUnsafe("快照索引文件超出安全大小上限".to_owned()));
    }
    if buf.iter().all(u8::is_ascii_whitespace) {
        return Ok(Vec::new());
    }
    serde_json::from_slice::<Vec<SkillSnapshotRecord>>(&buf)
        .map_err(|err| SkillError::InvalidSpec(format!("快照索引文件损坏: {err}")))
}

fn save_snapshot_index_locked(
    snapshot_dir: &Path,
    items: &[SkillSnapshotRecord],
) -> Result<(), SkillError> {
    let mut data = serde_json::to_vec_pretty(items)
        .map_err(|err| SkillError::InvalidSpec(format!("序列化快照索引失败: {err}")))?;
    data.push(b'\n');
    sys::fs_atomic::write_atomic(&snapshot_index_path(snapshot_dir), &data)?;
    Ok(())
}

/// 为白名单技能目标创建目录快照，并按每机最多 10 份滚动淘汰旧快照。
pub fn create_snapshot(
    env: &SkillEnv,
    snapshot_dir: Option<&Path>,
    req: &SnapshotRequest,
) -> Result<SkillSnapshotRecord, SkillError> {
    create_snapshot_with_limit(env, snapshot_dir, req, SKILL_MAX_SNAPSHOTS_PER_MACHINE, None)
}

/// 带自定义上限与 `preserve_id` 保护的快照创建接口。
pub fn create_snapshot_with_limit(
    env: &SkillEnv,
    snapshot_dir: Option<&Path>,
    req: &SnapshotRequest,
    max_snapshots: usize,
    preserve_id: Option<&str>,
) -> Result<SkillSnapshotRecord, SkillError> {
    let nenv = env.normalized();
    let snap_dir_buf = match snapshot_dir {
        Some(p) if !p.as_os_str().is_empty() => p.to_path_buf(),
        _ => PathBuf::from(central_snapshots_dir(&resolve_central_skills_dir(&nenv, None))),
    };
    if snap_dir_buf.as_os_str().is_empty() {
        return Err(SkillError::InvalidSpec("快照根目录未配置".to_owned()));
    }

    let (target_root, target_path) = resolve_whitelisted_skill_path(
        &nenv,
        &req.client_id,
        &req.root_path,
        &req.skill_name,
        false,
        &req.projects,
    )?;

    let _path_guard = acquire_path_lock(&target_path, &nenv.effective_os());
    create_snapshot_under_path_lock(
        &nenv,
        &snap_dir_buf,
        &target_root,
        &target_path,
        req,
        max_snapshots,
        preserve_id,
    )
}

fn create_snapshot_under_path_lock(
    nenv: &SkillEnv,
    snapshot_dir: &Path,
    target_root: &SkillTargetRoot,
    target_path: &str,
    req: &SnapshotRequest,
    max_snapshots: usize,
    preserve_id: Option<&str>,
) -> Result<SkillSnapshotRecord, SkillError> {
    fs::create_dir_all(snapshot_dir)?;
    let spec = lookup_spec(nenv, &target_root.client_id).ok_or_else(|| {
        SkillError::InvalidSpec(format!("未知技能代理: {:?}", target_root.client_id))
    })?;
    let clean_skill_name = validate_skill_rel_path(&spec, &req.skill_name)?;

    let now_ms = now_epoch_ms();
    let stamp = Utc::now().format("%Y%m%dT%H%M%S%.3fZ");
    let snap_id = format!("{}-{stamp}-{}", target_root.client_id, random_hex(4));

    let mut snap = SkillSnapshotRecord {
        id: snap_id.clone(),
        client_id: target_root.client_id.clone(),
        skill_name: clean_skill_name,
        scope: target_root.scope,
        root_path: normalize_slash_path(&target_root.path),
        target_path: normalize_slash_path(target_path),
        backup_rel_dir: None,
        existed_before: false,
        was_symlink: false,
        symlink_target: None,
        file_count: 0,
        total_bytes: 0,
        tree_sha256: None,
        reason: (!req.reason.trim().is_empty()).then(|| req.reason.trim().to_owned()),
        kind: req.kind,
        created_at_ms: now_ms,
    };

    let target_p = Path::new(target_path);
    match fs::symlink_metadata(target_p) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            snap.existed_before = false;
        }
        Err(err) => return Err(SkillError::Io(err)),
        Ok(lmeta) => {
            snap.existed_before = true;
            let is_symlink = lmeta.file_type().is_symlink();
            let is_junction = !is_symlink && is_symlink_or_reparse(&lmeta);
            if is_symlink {
                let lt = fs::read_link(target_p)?;
                snap.was_symlink = true;
                snap.symlink_target = Some(lt.to_string_lossy().into_owned());
            } else if is_junction {
                if let Ok(lt) = fs::read_link(target_p) {
                    let s = lt.to_string_lossy().into_owned();
                    if !s.is_empty() {
                        snap.was_symlink = true;
                        snap.symlink_target = Some(s);
                    }
                }
            }

            if !snap.was_symlink {
                let st = fs::metadata(target_p)?;
                if !st.is_dir() {
                    return Err(SkillError::InvalidSpec(format!(
                        "快照目标不是目录: {target_path}"
                    )));
                }
                let payload_rel = format!("{snap_id}/payload");
                let payload_abs = resolve_safe_snapshot_path(snapshot_dir, &payload_rel)?;
                let copy_res = copy_dir_bounded_safe(
                    target_p,
                    &payload_abs,
                    SNAPSHOT_MAX_FILES,
                    SNAPSHOT_MAX_TOTAL_BYTES,
                );
                let (file_count, total_bytes, tree_sha256) = match copy_res {
                    Ok(v) => v,
                    Err(err) => {
                        if let Ok(backup_root) = resolve_safe_snapshot_path(snapshot_dir, &snap_id) {
                            if let Err(rm_err) = fs::remove_dir_all(&backup_root) {
                                tracing::debug!(error = %rm_err, "清理失败快照目录出错");
                            }
                        }
                        return Err(err);
                    }
                };
                snap.backup_rel_dir = Some(snap_id.clone());
                snap.file_count = file_count;
                snap.total_bytes = total_bytes;
                snap.tree_sha256 = Some(tree_sha256);
            }
        }
    }

    let _idx_guard = lock_snapshot_index();
    let mut items = match load_snapshot_index_locked(snapshot_dir) {
        Ok(list) => list,
        Err(err) => {
            cleanup_single_backup_dir(snapshot_dir, snap.backup_rel_dir.as_deref());
            return Err(err);
        }
    };
    items.push(snap.clone());

    let preserve_slice: Vec<&str> = preserve_id.into_iter().collect();
    let (kept, evicted_dirs) = apply_rolling_host_limit(items, max_snapshots, &preserve_slice);
    if let Err(err) = save_snapshot_index_locked(snapshot_dir, &kept) {
        cleanup_single_backup_dir(snapshot_dir, snap.backup_rel_dir.as_deref());
        return Err(err);
    }
    cleanup_evicted_snapshot_dirs(snapshot_dir, &kept, &evicted_dirs);

    Ok(snap)
}

/// 按宿主机维度保留最新 `limit` 份快照，并在淘汰时强制豁免 `preserve_ids`（防止回滚最旧快照时在写入 `pre_restore` 阶段自淘汰）。
pub fn apply_rolling_host_limit(
    items: Vec<SkillSnapshotRecord>,
    limit: usize,
    preserve_ids: &[&str],
) -> (Vec<SkillSnapshotRecord>, Vec<String>) {
    if items.len() <= limit {
        return (items, Vec::new());
    }
    let mut preserve_set: HashSet<String> = HashSet::with_capacity(preserve_ids.len());
    for id in preserve_ids {
        let t = id.trim();
        if !t.is_empty() {
            preserve_set.insert(t.to_owned());
        }
    }

    let mut idxs: Vec<usize> = (0..items.len()).collect();
    idxs.sort_by(|&ia, &ib| {
        let ta = items.get(ia).map_or(0, |s| s.created_at_ms);
        let tb = items.get(ib).map_or(0, |s| s.created_at_ms);
        tb.cmp(&ta).then_with(|| ib.cmp(&ia))
    });

    let mut keep_flags = vec![false; items.len()];
    let mut kept_count: usize = 0;

    // 优先锁定受保护快照，确保正在恢复的源快照绝不会被滚动上限淘汰。
    for &idx in &idxs {
        if kept_count >= limit {
            break;
        }
        if let Some(s) = items.get(idx) {
            if preserve_set.contains(&s.id) {
                if let Some(slot) = keep_flags.get_mut(idx) {
                    if !*slot {
                        *slot = true;
                        kept_count += 1;
                    }
                }
            }
        }
    }
    for &idx in &idxs {
        if kept_count >= limit {
            break;
        }
        if let Some(slot) = keep_flags.get_mut(idx) {
            if !*slot {
                *slot = true;
                kept_count += 1;
            }
        }
    }

    let mut kept = Vec::with_capacity(kept_count);
    let mut evicted_dirs = Vec::new();
    for (idx, item) in items.into_iter().enumerate() {
        if keep_flags.get(idx).copied().unwrap_or(false) {
            kept.push(item);
        } else if let Some(rel) = item.backup_rel_dir {
            if !rel.is_empty() {
                evicted_dirs.push(rel);
            }
        }
    }
    (kept, evicted_dirs)
}

fn cleanup_single_backup_dir(snapshot_dir: &Path, backup_rel_dir: Option<&str>) {
    if let Some(rel) = backup_rel_dir {
        if let Ok(abs_dir) = resolve_safe_snapshot_path(snapshot_dir, rel) {
            if let Err(err) = fs::remove_dir_all(&abs_dir) {
                tracing::debug!(path = %abs_dir.display(), error = %err, "清理快照目录失败");
            }
        }
    }
}

fn cleanup_evicted_snapshot_dirs(
    snapshot_dir: &Path,
    remaining: &[SkillSnapshotRecord],
    candidates: &[String],
) {
    if candidates.is_empty() {
        return;
    }
    let mut in_use: HashSet<&str> = HashSet::with_capacity(remaining.len());
    for s in remaining {
        if let Some(ref rel) = s.backup_rel_dir {
            in_use.insert(rel.as_str());
        }
    }
    let mut seen: HashSet<&str> = HashSet::with_capacity(candidates.len());
    for rel in candidates {
        if rel.is_empty() || in_use.contains(rel.as_str()) || !seen.insert(rel.as_str()) {
            continue;
        }
        cleanup_single_backup_dir(snapshot_dir, Some(rel));
    }
}

/// 列出快照记录（可按代理 ID 过滤），按创建时间倒序排列。
pub fn list_snapshots(
    snapshot_dir: &Path,
    client_id: Option<&str>,
) -> Result<Vec<SkillSnapshotRecord>, SkillError> {
    let filter_client = client_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|raw| resolve_client_id(raw).unwrap_or_else(|| raw.to_ascii_lowercase()));

    let items = {
        let _guard = lock_snapshot_index();
        load_snapshot_index_locked(snapshot_dir)?
    };

    let mut out: Vec<SkillSnapshotRecord> = items
        .into_iter()
        .filter(|s| match filter_client.as_deref() {
            None => true,
            Some(want) => s.client_id == want,
        })
        .collect();
    out.sort_by(|a, b| {
        b.created_at_ms
            .cmp(&a.created_at_ms)
            .then_with(|| b.id.cmp(&a.id))
    });
    Ok(out)
}

/// 按 ID 查询单条快照记录。
pub fn get_snapshot(
    snapshot_dir: &Path,
    snapshot_id: &str,
) -> Result<SkillSnapshotRecord, SkillError> {
    let id = snapshot_id.trim();
    if id.is_empty() {
        return Err(SkillError::NotFound("快照 ID 为空".to_owned()));
    }
    let items = {
        let _guard = lock_snapshot_index();
        load_snapshot_index_locked(snapshot_dir)?
    };
    items
        .into_iter()
        .find(|s| s.id == id)
        .ok_or_else(|| SkillError::NotFound(format!("未找到技能快照: {id}")))
}

/// 删除指定快照 ID 及其备份负载目录（绝不触碰真实技能目录）。
pub fn delete_snapshots(snapshot_dir: &Path, ids: &[&str]) -> Result<usize, SkillError> {
    let mut id_set: HashSet<&str> = HashSet::with_capacity(ids.len());
    for id in ids {
        let t = id.trim();
        if !t.is_empty() {
            id_set.insert(t);
        }
    }
    if id_set.is_empty() {
        return Ok(0);
    }
    let _guard = lock_snapshot_index();
    let items = load_snapshot_index_locked(snapshot_dir)?;
    let mut kept = Vec::with_capacity(items.len());
    let mut removed_dirs = Vec::new();
    let mut deleted = 0;

    for s in items {
        if id_set.contains(s.id.as_str()) {
            deleted += 1;
            if let Some(rel) = s.backup_rel_dir {
                if !rel.is_empty() {
                    removed_dirs.push(rel);
                }
            }
        } else {
            kept.push(s);
        }
    }
    if deleted > 0 {
        save_snapshot_index_locked(snapshot_dir, &kept)?;
        cleanup_evicted_snapshot_dirs(snapshot_dir, &kept, &removed_dirs);
    }
    Ok(deleted)
}

/// 裁剪旧快照，仅保留最新 `keep_latest` 份。
pub fn prune_snapshots(snapshot_dir: &Path, keep_latest: usize) -> Result<usize, SkillError> {
    let _guard = lock_snapshot_index();
    let items = load_snapshot_index_locked(snapshot_dir)?;
    let total = items.len();
    let (kept, evicted) = apply_rolling_host_limit(items, keep_latest, &[]);
    let deleted = total.saturating_sub(kept.len());
    if deleted == 0 {
        return Ok(0);
    }
    save_snapshot_index_locked(snapshot_dir, &kept)?;
    cleanup_evicted_snapshot_dirs(snapshot_dir, &kept, &evicted);
    Ok(deleted)
}

/// 检查快照内容是否已与当前磁盘目标完全一致。
pub fn snapshot_matches_disk(snapshot_dir: &Path, snap: &SkillSnapshotRecord) -> bool {
    let target_p = Path::new(&snap.target_path);
    let lmeta = match fs::symlink_metadata(target_p) {
        Ok(m) => m,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return !snap.existed_before,
        Err(_) => return false,
    };
    if !snap.existed_before {
        return false;
    }
    if snap.was_symlink {
        if !lmeta.file_type().is_symlink() {
            return false;
        }
        return fs::read_link(target_p)
            .ok()
            .is_some_and(|lt| Some(lt.to_string_lossy().into_owned()) == snap.symlink_target);
    }
    if !lmeta.is_dir() {
        return false;
    }
    let Some(ref rel) = snap.backup_rel_dir else {
        return false;
    };
    let Ok(payload_dir) = resolve_safe_snapshot_path(snapshot_dir, &format!("{rel}/payload"))
    else {
        return false;
    };
    let Ok(snap_hash) = compute_tree_sha256(&payload_dir) else {
        return false;
    };
    let Ok(cur_hash) = compute_tree_sha256(target_p) else {
        return false;
    };
    cur_hash.tree_sha256 == snap_hash.tree_sha256
}

/// 安全恢复指定快照到原白名单技能路径（支持 CAS 哈希校验、`preserve_id` 防自淘汰、`pre_restore` 保护快照与原子交换）。
pub fn restore_snapshot(
    env: &SkillEnv,
    snapshot_dir: Option<&Path>,
    snapshot_id: &str,
    opts: &RestoreSnapshotOptions,
) -> Result<RestoreSnapshotOutcome, SkillError> {
    let nenv = env.normalized();
    let snap_dir_buf = match snapshot_dir {
        Some(p) if !p.as_os_str().is_empty() => p.to_path_buf(),
        _ => PathBuf::from(central_snapshots_dir(&resolve_central_skills_dir(&nenv, None))),
    };
    let snap = get_snapshot(&snap_dir_buf, snapshot_id)?;

    // 1. 目标白名单与项目写权限校验。
    let (target_root, resolved_target) = resolve_whitelisted_skill_path(
        &nenv,
        &snap.client_id,
        &snap.root_path,
        &snap.skill_name,
        true,
        &opts.projects,
    )?;
    if !snap.target_path.is_empty()
        && normalize_compare_path(&resolved_target, &nenv.target_os)
            != normalize_compare_path(&snap.target_path, &nenv.target_os)
    {
        return Err(SkillError::ArchiveUnsafe(format!(
            "快照目标路径与白名单解析结果不一致: {} != {}",
            snap.target_path, resolved_target
        )));
    }

    // 2. CAS 预期当前树哈希守卫。
    if let Some(want_hash) = opts
        .expected_tree_sha256
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let cur_hash = compute_tree_sha256(Path::new(&resolved_target))
            .map(|h| h.tree_sha256)
            .unwrap_or_default();
        if !cur_hash.eq_ignore_ascii_case(want_hash) {
            return Err(SkillError::TargetConflict(format!(
                "CAS 校验失败：当前目标树哈希 {cur_hash:?} 与期望值 {want_hash:?} 不一致"
            )));
        }
    }

    // 3. 若磁盘已与快照一致则直接短路返回。
    if snapshot_matches_disk(&snap_dir_buf, &snap) {
        return Ok(RestoreSnapshotOutcome {
            restored_id: snap.id,
            client_id: target_root.client_id,
            skill_name: snap.skill_name,
            target_path: normalize_slash_path(&resolved_target),
            removed_target: false,
            already_matched: true,
            pre_restore_snapshot_id: None,
            restored_tree_sha256: snap.tree_sha256,
        });
    }

    // 4. 校验快照负载完整性（含 TreeSHA256 校验）。
    let mut payload_abs: Option<PathBuf> = None;
    if snap.existed_before && !snap.was_symlink {
        let backup_rel = snap
            .backup_rel_dir
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| SkillError::NotFound(format!("快照缺少备份目录: {}", snap.id)))?;
        let _ = resolve_safe_snapshot_path(&snap_dir_buf, backup_rel)?;
        let p = resolve_safe_snapshot_path(&snap_dir_buf, &format!("{backup_rel}/payload"))?;
        if !fs::metadata(&p).is_ok_and(|m| m.is_dir()) {
            return Err(SkillError::NotFound(format!(
                "快照负载目录缺失或非目录: {}",
                snap.id
            )));
        }
        if let Some(ref recorded_hash) = snap.tree_sha256 {
            if !recorded_hash.is_empty() {
                let actual = compute_tree_sha256(&p)?;
                if actual.tree_sha256 != *recorded_hash {
                    return Err(SkillError::ArchiveUnsafe(format!(
                        "快照负载哈希校验失败（可能已被篡改）: {} != {}",
                        actual.tree_sha256, recorded_hash
                    )));
                }
            }
        }
        payload_abs = Some(p);
    }
    if snap.existed_before && snap.was_symlink {
        let lt = snap.symlink_target.as_deref().unwrap_or("");
        if lt.trim().is_empty() || lt.contains('\0') {
            return Err(SkillError::ArchiveUnsafe(format!(
                "快照符号链接目标非法: {}",
                snap.id
            )));
        }
    }

    let _path_guard = acquire_path_lock(&resolved_target, &nenv.effective_os());
    let target_p = Path::new(&resolved_target);

    // 5. 在创建 pre_restore 快照之前，先在目标同级目录暂存恢复负载，确保满 10 份淘汰与异常校验均零风险。
    let mut staged_path: Option<PathBuf> = None;
    if snap.existed_before {
        let parent_dir = target_p
            .parent()
            .ok_or_else(|| SkillError::InvalidSpec("恢复目标缺少父目录".to_owned()))?;
        fs::create_dir_all(parent_dir)?;
        let base_name = target_p
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "skill".to_owned());
        let stage = parent_dir.join(format!(".{base_name}.restore.{}", random_hex(6)));
        if snap.was_symlink {
            let link_target = snap.symlink_target.as_deref().unwrap_or("");
            create_dir_symlink_or_err(Path::new(link_target), &stage)?;
        } else if let Some(ref payload) = payload_abs {
            if let Err(err) = copy_dir_bounded_safe(
                payload,
                &stage,
                SNAPSHOT_MAX_FILES,
                SNAPSHOT_MAX_TOTAL_BYTES,
            ) {
                if let Err(rm_err) = remove_path_entry(&stage) {
                    tracing::debug!(path = %stage.display(), error = %rm_err, "清理暂存恢复目录失败");
                }
                return Err(err);
            }
        }
        staged_path = Some(stage);
    }

    // 6. 创建 pre_restore 保护快照，显式传入 preserve_id = snap.id 防止自淘汰。
    let pre_restore_snapshot_id = if !opts.skip_pre_restore_backup {
        match create_snapshot_under_path_lock(
            &nenv,
            &snap_dir_buf,
            &target_root,
            &resolved_target,
            &SnapshotRequest {
                client_id: target_root.client_id.clone(),
                root_path: target_root.path.clone(),
                skill_name: snap.skill_name.clone(),
                reason: format!("pre_restore:{}", snap.id),
                kind: SkillSnapshotKind::PreRestore,
                projects: opts.projects.clone(),
            },
            SKILL_MAX_SNAPSHOTS_PER_MACHINE,
            Some(&snap.id),
        ) {
            Ok(pre_snap) => Some(pre_snap.id),
            Err(err) => {
                if let Some(ref st) = staged_path {
                    if let Err(rm_err) = remove_path_entry(st) {
                        tracing::debug!(path = %st.display(), error = %rm_err, "清理暂存恢复目录失败");
                    }
                }
                return Err(err);
            }
        }
    } else {
        None
    };

    // 7. 原子替换目标路径或删除目标（existed_before == false）。
    if !snap.existed_before {
        remove_path_entry(target_p)?;
        return Ok(RestoreSnapshotOutcome {
            restored_id: snap.id,
            client_id: target_root.client_id,
            skill_name: snap.skill_name,
            target_path: normalize_slash_path(&resolved_target),
            removed_target: true,
            already_matched: false,
            pre_restore_snapshot_id,
            restored_tree_sha256: None,
        });
    }

    if let Some(stage) = staged_path {
        if let Err(err) = swap_path_atomically(&stage, target_p) {
            if let Err(rm_err) = remove_path_entry(&stage) {
                tracing::debug!(path = %stage.display(), error = %rm_err, "清理暂存恢复目录失败");
            }
            return Err(err);
        }
    }

    let restored_tree_sha256 = compute_tree_sha256(target_p)
        .ok()
        .map(|h| h.tree_sha256)
        .or(snap.tree_sha256);

    Ok(RestoreSnapshotOutcome {
        restored_id: snap.id,
        client_id: target_root.client_id,
        skill_name: snap.skill_name,
        target_path: normalize_slash_path(&resolved_target),
        removed_target: false,
        already_matched: false,
        pre_restore_snapshot_id,
        restored_tree_sha256,
    })
}

pub(crate) fn remove_path_entry(target_path: &Path) -> Result<(), SkillError> {
    let lmeta = match fs::symlink_metadata(target_path) {
        Ok(m) => m,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(SkillError::Io(err)),
    };
    if lmeta.file_type().is_symlink() || is_symlink_or_reparse(&lmeta) {
        // Windows 目录符号链接或 Junction 需用 remove_dir，普通符号链接用 remove_file。
        #[cfg(windows)]
        {
            if fs::remove_dir(target_path).is_ok() {
                return Ok(());
            }
        }
        fs::remove_file(target_path)?;
        return Ok(());
    }
    if lmeta.is_dir() {
        fs::remove_dir_all(target_path)?;
    } else {
        fs::remove_file(target_path)?;
    }
    Ok(())
}

/// 将 `staged_path` 原子替换至 `target_path`；若目标已存在则先暂移至同级备份名，失败自动回滚。
pub(crate) fn swap_path_atomically(staged_path: &Path, target_path: &Path) -> Result<(), SkillError> {
    let mut old_backup: Option<PathBuf> = None;
    match fs::symlink_metadata(target_path) {
        Ok(_) => {
            let parent = target_path
                .parent()
                .ok_or_else(|| SkillError::InvalidSpec("目标路径缺少父目录".to_owned()))?;
            let base = target_path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| "skill".to_owned());
            let backup = parent.join(format!(".{base}.prev.{}", random_hex(6)));
            fs::rename(target_path, &backup)?;
            old_backup = Some(backup);
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(SkillError::Io(err)),
    }

    if let Err(err) = fs::rename(staged_path, target_path) {
        if let Some(ref backup) = old_backup {
            if let Err(rb_err) = fs::rename(backup, target_path) {
                tracing::warn!(error = %rb_err, "原子切换失败后回滚旧目录出错");
            }
        }
        return Err(SkillError::Io(err));
    }

    if let Some(ref backup) = old_backup {
        if let Err(rm_err) = remove_path_entry(backup) {
            tracing::debug!(path = %backup.display(), error = %rm_err, "清理旧备份目录失败");
        }
    }
    Ok(())
}

fn create_dir_symlink_or_err(src: &Path, dst: &Path) -> Result<(), SkillError> {
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(src, dst)?;
        Ok(())
    }
    #[cfg(windows)]
    {
        std::os::windows::fs::symlink_dir(src, dst)?;
        Ok(())
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (src, dst);
        Err(SkillError::InvalidSpec("当前平台不支持符号链接".to_owned()))
    }
}

/// 安全有界复制技能目录树（拒绝逃逸符号链接，限制文件数与总字节数，并返回标准 `TreeSHA256`）。
fn copy_dir_bounded_safe(
    src_root: &Path,
    dst_root: &Path,
    max_files: usize,
    max_bytes: i64,
) -> Result<(usize, i64, String), SkillError> {
    let real_src = fs::canonicalize(src_root)?;
    fs::create_dir_all(dst_root)?;

    let mut file_count: usize = 0;
    let mut total_bytes: i64 = 0;
    let mut visited_dirs: HashSet<PathBuf> = HashSet::with_capacity(8);
    visited_dirs.insert(real_src.clone());

    copy_dir_walk(
        &real_src,
        &real_src,
        dst_root,
        "",
        max_files,
        max_bytes,
        &mut visited_dirs,
        &mut file_count,
        &mut total_bytes,
    )?;

    let tree_res = compute_tree_sha256(dst_root)?;
    Ok((file_count, total_bytes, tree_res.tree_sha256))
}

#[expect(
    clippy::too_many_arguments,
    reason = "有界目录复制递归状态显式传参，避免堆分配上下文对象"
)]
fn copy_dir_walk(
    real_src: &Path,
    cur_src: &Path,
    cur_dst: &Path,
    rel_prefix: &str,
    max_files: usize,
    max_bytes: i64,
    visited_dirs: &mut HashSet<PathBuf>,
    file_count: &mut usize,
    total_bytes: &mut i64,
) -> Result<(), SkillError> {
    let mut names: Vec<std::ffi::OsString> = fs::read_dir(cur_src)?
        .filter_map(|r| r.ok().map(|e| e.file_name()))
        .collect();
    names.sort();

    for name_os in names {
        let name = name_os.to_string_lossy();
        if name.is_empty() || name == "." || name == ".." {
            continue;
        }
        let src_path = cur_src.join(&name_os);
        let dst_path = cur_dst.join(&name_os);
        let rel_slash = if rel_prefix.is_empty() {
            name.into_owned()
        } else {
            format!("{rel_prefix}/{name}")
        };

        let lmeta = fs::symlink_metadata(&src_path)?;
        if lmeta.file_type().is_symlink() {
            let resolved = resolve_symlink_target(&src_path)?;
            ensure_strictly_inside(real_src, &resolved, Path::new(&rel_slash))?;
            let link_target = fs::read_link(&src_path)?;
            let final_target = if link_target.is_absolute() {
                resolved
                    .strip_prefix(cur_src)
                    .map_or(link_target, Path::to_path_buf)
            } else {
                link_target
            };
            *file_count = file_count.saturating_add(1);
            if *file_count > max_files {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "快照文件数超过上限 {max_files}"
                )));
            }
            #[cfg(unix)]
            {
                std::os::unix::fs::symlink(&final_target, &dst_path)?;
            }
            #[cfg(windows)]
            {
                if fs::metadata(&resolved).is_ok_and(|m| m.is_dir()) {
                    std::os::windows::fs::symlink_dir(&final_target, &dst_path)?;
                } else {
                    std::os::windows::fs::symlink_file(&final_target, &dst_path)?;
                }
            }
            continue;
        }

        if is_symlink_or_reparse(&lmeta) {
            let resolved = fs::canonicalize(&src_path).map_err(|err| {
                SkillError::ArchiveUnsafe(format!("快照包含无法校验的重解析点 ({rel_slash}): {err}"))
            })?;
            ensure_strictly_inside(real_src, &resolved, Path::new(&rel_slash))?;
        }

        if lmeta.is_dir() {
            let canon_dir = fs::canonicalize(&src_path)?;
            ensure_strictly_inside(real_src, &canon_dir, Path::new(&rel_slash))?;
            if !visited_dirs.insert(canon_dir) {
                continue;
            }
            fs::create_dir_all(&dst_path)?;
            copy_dir_walk(
                real_src,
                &src_path,
                &dst_path,
                &rel_slash,
                max_files,
                max_bytes,
                visited_dirs,
                file_count,
                total_bytes,
            )?;
            continue;
        }

        if !lmeta.is_file() {
            continue;
        }

        *file_count = file_count.saturating_add(1);
        if *file_count > max_files {
            return Err(SkillError::ArchiveUnsafe(format!(
                "快照文件数超过上限 {max_files}"
            )));
        }
        let remaining = max_bytes - *total_bytes;
        if remaining < 0 {
            return Err(SkillError::ArchiveUnsafe(format!(
                "快照总大小超过上限 {max_bytes} 字节"
            )));
        }

        let file = fs::File::open(&src_path)?;
        let limit_u64 = u64::try_from(remaining).unwrap_or(0);
        let mut buf = Vec::new();
        file.take(limit_u64.saturating_add(1)).read_to_end(&mut buf)?;
        if u64::try_from(buf.len()).unwrap_or(u64::MAX) > limit_u64 {
            return Err(SkillError::ArchiveUnsafe(format!(
                "快照总大小超过上限 {max_bytes} 字节"
            )));
        }
        fs::write(&dst_path, &buf)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = safe_unix_file_mode(lmeta.permissions().mode());
            if let Err(err) = fs::set_permissions(&dst_path, fs::Permissions::from_mode(mode)) {
                tracing::debug!(path = %dst_path.display(), error = %err, "快照文件恢复权限失败");
            }
        }
        *total_bytes = total_bytes.saturating_add(i64::try_from(buf.len()).unwrap_or(i64::MAX));
    }
    Ok(())
}
