//! 白名单路径 containment 校验、16 跳符号链接环检测与进程内按规范路径维度的互斥锁。

use std::fs;
use std::path::{Component, Path, PathBuf};
use std::sync::{Condvar, Mutex, OnceLock};

use core_types::skill::SkillClientEnv;
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};

use crate::clients::discovery::{discover_targets, DiscoverOptions};
use crate::clients::env::{
    canonical_dir_key, has_parent_traversal, host_os_name, is_absolute_cross_platform_path,
    join_os_path, looks_like_windows_path, normalize_compare_path, normalize_slash_path, SkillEnv,
};
use crate::clients::presets::{
    lookup_spec, primary_global_target, ProjectBinding, SkillClientSpec, SkillTargetRoot,
};
use crate::hash::{has_windows_drive_prefix, is_path_within_root};
use crate::SkillError;

pub const MAX_SYMLINK_HOPS: usize = 16;

struct PathLockState {
    in_use: bool,
    waiters: usize,
}

struct PathLockRegistry {
    map: Mutex<HashMap<String, PathLockState>>,
    cond: Condvar,
}

static PATH_LOCKS: OnceLock<PathLockRegistry> = OnceLock::new();

/// 按规范物理路径维度的进程内互斥锁守卫。
pub struct PathLockGuard {
    key: String,
}

impl Drop for PathLockGuard {
    fn drop(&mut self) {
        if let Some(reg) = PATH_LOCKS.get() {
            let mut guard = match reg.map.lock() {
                Ok(g) => g,
                Err(poisoned) => poisoned.into_inner(),
            };
            let should_notify = if let Some(state) = guard.get_mut(&self.key) {
                state.in_use = false;
                if state.waiters == 0 {
                    let _ = guard.remove(&self.key);
                    false
                } else {
                    true
                }
            } else {
                false
            };
            if should_notify {
                reg.cond.notify_all();
            }
        }
    }
}

/// 获取指定路径在进程内的规范路径互斥锁，防止并发部署与快照回滚冲突。
pub fn acquire_path_lock(target_path: &str, target_os: &str) -> PathLockGuard {
    let key = path_lock_key(target_path, target_os);
    let reg = PATH_LOCKS.get_or_init(|| PathLockRegistry {
        map: Mutex::new(HashMap::with_capacity(32)),
        cond: Condvar::new(),
    });
    let mut guard = match reg.map.lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    let already_in_use = guard.get(&key).is_some_and(|s| s.in_use);
    if !already_in_use {
        let entry = guard.entry(key.clone()).or_insert(PathLockState {
            in_use: false,
            waiters: 0,
        });
        entry.in_use = true;
    } else {
        if let Some(entry) = guard.get_mut(&key) {
            entry.waiters = entry.waiters.saturating_add(1);
        }
        while guard.get(&key).is_some_and(|s| s.in_use) {
            guard = match reg.cond.wait(guard) {
                Ok(g) => g,
                Err(poisoned) => poisoned.into_inner(),
            };
        }
        let entry = guard.entry(key.clone()).or_insert(PathLockState {
            in_use: false,
            waiters: 0,
        });
        entry.waiters = entry.waiters.saturating_sub(1);
        entry.in_use = true;
    }
    PathLockGuard { key }
}

fn path_lock_key(target_path: &str, target_os: &str) -> String {
    if let Ok(resolved) = resolve_symlink_target(Path::new(target_path)) {
        return canonical_dir_key(&resolved.to_string_lossy(), target_os);
    }
    canonical_dir_key(target_path, target_os)
}

/// 最多跟随 16 跳符号链接定位最终目标路径，防范循环链接与超深跳转。
pub fn resolve_symlink_target(target_path: &Path) -> Result<PathBuf, SkillError> {
    let raw = target_path.to_string_lossy();
    if host_os_name() != "windows" && looks_like_windows_path(&raw) {
        return Ok(target_path.to_path_buf());
    }
    let mut cur = lexical_clean(target_path);
    let mut visited: HashSet<String> = HashSet::with_capacity(4);

    for hop in 0..=MAX_SYMLINK_HOPS {
        let norm_cur = normalize_slash_path(&cur.to_string_lossy());
        if !visited.insert(norm_cur) {
            return Err(SkillError::ArchiveUnsafe(format!(
                "检测到符号链接循环引用: {}",
                target_path.display()
            )));
        }
        let meta = match fs::symlink_metadata(&cur) {
            Ok(m) => m,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(cur),
            Err(err) => return Err(SkillError::Io(err)),
        };
        if !meta.file_type().is_symlink() {
            return Ok(cur);
        }
        if hop == MAX_SYMLINK_HOPS {
            return Err(SkillError::ArchiveUnsafe(format!(
                "符号链接跳转深度超过安全上限 ({MAX_SYMLINK_HOPS}): {}",
                target_path.display()
            )));
        }
        let link_target = fs::read_link(&cur)?;
        let next = if link_target.is_absolute() {
            link_target
        } else if let Some(parent) = cur.parent() {
            parent.join(link_target)
        } else {
            link_target
        };
        cur = lexical_clean(&next);
    }
    Err(SkillError::ArchiveUnsafe(format!(
        "符号链接跳转深度超过安全上限: {}",
        target_path.display()
    )))
}

pub fn validate_project_binding_root(raw: &str) -> Result<String, SkillError> {
    let s = raw.trim();
    if s.is_empty() {
        return Err(SkillError::InvalidSpec("项目根目录为空".to_owned()));
    }
    if has_parent_traversal(s) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "项目根目录包含父级穿越: {raw:?}"
        )));
    }
    if !is_absolute_cross_platform_path(s) {
        return Err(SkillError::InvalidSpec(format!(
            "项目根目录必须为绝对路径: {raw:?}"
        )));
    }
    Ok(s.to_owned())
}

/// 校验单技能在目标根目录下的相对路径（拒绝空字节、`..`、绝对路径、隐藏段、保留名及超深嵌套）。
pub fn validate_skill_rel_path(spec: &SkillClientSpec, raw: &str) -> Result<String, SkillError> {
    let s = raw.trim();
    if s.is_empty() {
        return Err(SkillError::InvalidSpec("技能名称为空".to_owned()));
    }
    if has_parent_traversal(s) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "技能路径包含越界穿越: {raw:?}"
        )));
    }
    if is_absolute_cross_platform_path(s)
        || s.starts_with('/')
        || s.starts_with('\\')
        || has_windows_drive_prefix(s)
    {
        return Err(SkillError::InvalidSpec(format!(
            "技能路径必须为相对路径: {raw:?}"
        )));
    }
    let norm = s.replace('\\', "/");
    if norm.ends_with('/') {
        return Err(SkillError::InvalidSpec(format!(
            "技能路径不允许末尾斜杠: {raw:?}"
        )));
    }
    let segs: Vec<&str> = norm.split('/').collect();
    let max_depth = spec.max_scan_depth.max(1);
    if segs.len() > max_depth {
        return Err(SkillError::InvalidSpec(format!(
            "技能路径 {raw:?} 超过代理 {:?} 允许的最大扫描深度 {max_depth}",
            spec.id
        )));
    }

    let mut reserved: HashSet<String> = HashSet::with_capacity(4 + spec.reserved_names.len());
    reserved.insert(".trash".to_owned());
    reserved.insert(".staging".to_owned());
    for r in &spec.reserved_names {
        let low = r.trim().to_ascii_lowercase();
        if !low.is_empty() {
            reserved.insert(low);
        }
    }

    for (idx, seg) in segs.iter().enumerate() {
        if seg.is_empty() || *seg == "." || *seg == ".." {
            return Err(SkillError::InvalidSpec(format!("技能路径段非法: {raw:?}")));
        }
        if seg.starts_with('.') {
            return Err(SkillError::InvalidSpec(format!(
                "技能路径不允许隐藏目录段: {seg:?}"
            )));
        }
        if idx == 0 && reserved.contains(&seg.to_ascii_lowercase()) {
            return Err(SkillError::InvalidSpec(format!(
                "技能名称 {seg:?} 为代理 {:?} 的保留目录名",
                spec.id
            )));
        }
        if seg
            .chars()
            .any(|c| u32::from(c) < 0x20 || matches!(c, '<' | '>' | ':' | '"' | '|' | '?' | '*'))
        {
            return Err(SkillError::InvalidSpec(format!(
                "技能名称包含非法文件名字符: {raw:?}"
            )));
        }
    }

    Ok(segs.join("/"))
}

/// 校验并返回代理允许操作的目标技能根目录（白名单校验 + 项目写入授权校验）。
pub fn validate_target_root(
    env: &SkillEnv,
    client_id: &str,
    requested_path: &str,
    for_write: bool,
    projects: &[ProjectBinding],
) -> Result<SkillTargetRoot, SkillError> {
    let nenv = env.normalized();
    let spec = lookup_spec(&nenv, client_id)
        .ok_or_else(|| SkillError::InvalidSpec(format!("未知技能代理: {client_id:?}")))?;

    let req = requested_path.trim();
    if req.is_empty() {
        return primary_global_target(&spec.id, &nenv);
    }
    if has_parent_traversal(req) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "目标根目录包含越界穿越: {requested_path:?}"
        )));
    }

    let report = discover_targets(
        &nenv,
        &DiscoverOptions {
            client_ids: vec![spec.id.clone()],
            projects: projects.to_vec(),
            include_orca: true,
            include_wsl: true,
            include_universal: true,
        },
    );

    let mut project_write_by_root: HashMap<String, bool> = HashMap::with_capacity(projects.len());
    for p in projects {
        if let Ok(clean_root) = validate_project_binding_root(&p.root_path) {
            project_write_by_root.insert(
                canonical_dir_key(&clean_root, &nenv.target_os),
                p.write_enabled,
            );
        }
    }

    let req_norm = normalize_compare_path(req, &nenv.target_os);
    let req_canon = canonical_dir_key(req, &nenv.target_os);

    for t in report.all_targets {
        if t.client_id != spec.id {
            continue;
        }
        let t_norm = normalize_compare_path(&t.path, &nenv.target_os);
        let t_canon = if t.canonical_path.is_empty() {
            canonical_dir_key(&t.path, &nenv.target_os)
        } else {
            t.canonical_path.clone()
        };
        if t_norm == req_norm || (!t_canon.is_empty() && !req_canon.is_empty() && t_canon == req_canon)
        {
            if t.origin == SkillClientEnv::Project && for_write {
                let pr_key = canonical_dir_key(
                    t.project_root.as_deref().unwrap_or(""),
                    &nenv.target_os,
                );
                if !project_write_by_root.get(&pr_key).copied().unwrap_or(false) {
                    return Err(SkillError::TargetConflict(format!(
                        "项目未开启技能写入权限: {}",
                        t.project_root.as_deref().unwrap_or("")
                    )));
                }
            }
            return Ok(t);
        }
    }

    Err(SkillError::ArchiveUnsafe(format!(
        "目标路径 {requested_path:?} 不在代理 {:?} 的允许白名单内",
        spec.id
    )))
}

/// 校验目标根目录白名单与技能名合法性，并返回受限的最终目标技能路径。
pub fn resolve_whitelisted_skill_path(
    env: &SkillEnv,
    client_id: &str,
    root_path: &str,
    skill_rel_path: &str,
    for_write: bool,
    projects: &[ProjectBinding],
) -> Result<(SkillTargetRoot, String), SkillError> {
    let nenv = env.normalized();
    let target = validate_target_root(&nenv, client_id, root_path, for_write, projects)?;
    let spec = lookup_spec(&nenv, &target.client_id).ok_or_else(|| {
        SkillError::InvalidSpec(format!("未知技能代理: {:?}", target.client_id))
    })?;
    let clean_rel = validate_skill_rel_path(&spec, skill_rel_path)?;
    let segs: Vec<&str> = clean_rel.split('/').collect();
    let full_path = join_os_path(&nenv.target_os, &target.path, &segs);

    if !(host_os_name() != "windows" && looks_like_windows_path(&target.path)) {
        let full_p = Path::new(&full_path);
        let root_p = Path::new(&target.path);
        if let Some(parent_p) = full_p.parent() {
            if normalize_compare_path(&parent_p.to_string_lossy(), &nenv.target_os)
                != normalize_compare_path(&target.path, &nenv.target_os)
            {
                let _ = validate_contained_path(root_p, parent_p)?;
            }
        }
        let _ = validate_lexical_containment(root_p, full_p)?;
    }

    Ok((target, full_path))
}

/// 校验 `target_path` 严格位于 `root_dir` 内部（包含词法边界检查与软链越界检查）。
pub fn validate_contained_path(root_dir: &Path, target_path: &Path) -> Result<PathBuf, SkillError> {
    if root_dir.as_os_str().is_empty() || target_path.as_os_str().is_empty() {
        return Err(SkillError::InvalidSpec("根目录或目标路径为空".to_owned()));
    }
    if has_parent_traversal(&target_path.to_string_lossy()) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "目标路径包含父目录穿越: {}",
            target_path.display()
        )));
    }

    let abs_cand = validate_lexical_containment(root_dir, target_path)?;
    let abs_root = make_abs(root_dir)?;
    let real_root = match fs::canonicalize(&abs_root) {
        Ok(r) => r,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(abs_cand),
        Err(err) => return Err(SkillError::Io(err)),
    };

    if let Ok(lst) = fs::symlink_metadata(&abs_cand) {
        if lst.file_type().is_symlink() {
            let resolved = resolve_symlink_target(&abs_cand)?;
            ensure_resolved_or_ancestor_inside(&real_root, &resolved, target_path)?;
        }
    }

    ensure_resolved_or_ancestor_inside(&real_root, &abs_cand, target_path)?;
    Ok(abs_cand)
}

pub(crate) fn ensure_resolved_or_ancestor_inside(
    real_root: &Path,
    candidate: &Path,
    orig_label: &Path,
) -> Result<(), SkillError> {
    if let Ok(real_cand) = fs::canonicalize(candidate) {
        return ensure_strictly_inside(real_root, &real_cand, orig_label);
    }
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    let mut cur = lexical_clean(candidate);
    while let Some(parent) = cur.parent() {
        if parent == cur {
            break;
        }
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        cur = parent.to_path_buf();
        if let Ok(mut real_anc) = fs::canonicalize(&cur) {
            for seg in tail.iter().rev() {
                real_anc.push(seg);
            }
            return ensure_strictly_inside(real_root, &real_anc, orig_label);
        }
    }
    ensure_strictly_inside(real_root, candidate, orig_label)
}

pub(crate) fn ensure_strictly_inside(
    real_root: &Path,
    real_cand: &Path,
    orig_label: &Path,
) -> Result<(), SkillError> {
    let abs_root = make_abs(real_root)?;
    let abs_cand = make_abs(real_cand)?;
    if abs_cand == abs_root || !is_path_within_root(&abs_root, &abs_cand) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "路径解析后逃逸出受限根目录: {}",
            orig_label.display()
        )));
    }
    Ok(())
}

fn validate_lexical_containment(root_dir: &Path, target_path: &Path) -> Result<PathBuf, SkillError> {
    let abs_root = make_abs(root_dir)?;
    let abs_cand = make_abs(target_path)?;
    if abs_cand == abs_root || !is_path_within_root(&abs_root, &abs_cand) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "路径 {} 越界于根目录 {}",
            target_path.display(),
            root_dir.display()
        )));
    }
    Ok(abs_cand)
}

fn make_abs(p: &Path) -> Result<PathBuf, SkillError> {
    let abs = if p.is_absolute() {
        p.to_path_buf()
    } else {
        std::env::current_dir()?.join(p)
    };
    Ok(lexical_clean(&abs))
}

fn lexical_clean(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    out.push(comp.as_os_str());
                }
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}
