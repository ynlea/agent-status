//! 技能目录树确定性哈希（`TreeSHA256`）、文本跨平台换行归一化与归档路径安全校验。

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use core_types::skill::{
    is_valid_skill_slug, SkillFileEntry, SKILL_TRACKED_MANIFEST_FILENAME,
};
use foldhash::{HashSet, HashSetExt};
use sha2::{Digest, Sha256};

use crate::SkillError;

/// 新版轻芽技能受管追踪清单文件名，同样需从树哈希与打包中排除。
pub const SKILL_QINGYA_MANIFEST_FILENAME: &str = ".qingya-skill.json";

/// 目录树确定性哈希与文件清单结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TreeHashResult {
    pub tree_sha256: String,
    pub file_count: usize,
    pub total_bytes: i64,
    pub files: Vec<SkillFileEntry>,
}

/// 单次遍历读盘产出的目录树哈希与审计字节快照，避免重复遍历与读取磁盘。
#[derive(Debug, Clone)]
pub struct SkillDirSinglePass {
    pub real_root: PathBuf,
    pub stat_fp: String,
    pub tree: TreeHashResult,
    pub audit_files: BTreeMap<String, Vec<u8>>,
}

/// 仅采集元数据（相对路径、大小、修改时间纳秒、可执行位）生成轻量目录指纹，用于增量缓存判定。
pub fn compute_dir_stat_fingerprint(root_dir: &Path) -> Result<(PathBuf, String), SkillError> {
    let real_root = fs::canonicalize(root_dir)?;
    if !fs::metadata(&real_root)?.is_dir() {
        return Err(SkillError::InvalidSpec(format!(
            "技能路径不是目录: {}",
            root_dir.display()
        )));
    }
    let mut entries: Vec<(String, u64, u128, bool)> = Vec::new();
    let mut visited_dirs: HashSet<PathBuf> = HashSet::with_capacity(8);
    visited_dirs.insert(real_root.clone());
    walk_tree_for_stat(&real_root, &real_root, "", &mut visited_dirs, &mut entries)?;
    entries.sort_by(|a, b| a.0.cmp(&b.0));

    let mut hasher = Sha256::new();
    let mut line_buf = String::with_capacity(128);
    for (rel, len, mtime_ns, is_exec) in entries {
        line_buf.clear();
        if let Err(err) = writeln!(line_buf, "S {rel} {len} {mtime_ns} {is_exec}") {
            return Err(SkillError::InvalidSpec(format!("构造目录指纹行失败: {err}")));
        }
        hasher.update(line_buf.as_bytes());
    }
    Ok((real_root, hex::encode(hasher.finalize())))
}

fn meta_mtime_nanos(meta: &fs::Metadata) -> u128 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_nanos())
}

fn walk_tree_for_stat(
    real_root: &Path,
    cur_dir: &Path,
    rel_prefix: &str,
    visited_dirs: &mut HashSet<PathBuf>,
    entries: &mut Vec<(String, u64, u128, bool)>,
) -> Result<(), SkillError> {
    let rd = fs::read_dir(cur_dir)?;
    for entry_res in rd {
        let ent = entry_res?;
        let name_os = ent.file_name();
        let name = name_os.to_string_lossy();
        if should_exclude_entry_name(&name) {
            continue;
        }
        let full_path = cur_dir.join(&name_os);
        let rel_slash = if rel_prefix.is_empty() {
            name.into_owned()
        } else {
            format!("{rel_prefix}/{name}")
        };

        let lmeta = fs::symlink_metadata(&full_path)?;
        let (target_path, target_meta) = if is_symlink_or_reparse(&lmeta) {
            let resolved = fs::canonicalize(&full_path).map_err(|err| {
                SkillError::ArchiveUnsafe(format!(
                    "符号链接无法解析或损坏 ({rel_slash}): {err}"
                ))
            })?;
            if !is_path_within_root(real_root, &resolved) {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "符号链接逃逸出技能根目录: {rel_slash} -> {}",
                    resolved.display()
                )));
            }
            let rmeta = fs::metadata(&resolved).map_err(|err| {
                SkillError::ArchiveUnsafe(format!(
                    "符号链接目标不可访问 ({rel_slash}): {err}"
                ))
            })?;
            (resolved, rmeta)
        } else {
            (full_path, lmeta)
        };

        if target_meta.is_dir() {
            let canon_dir = fs::canonicalize(&target_path)?;
            if !visited_dirs.insert(canon_dir) {
                continue;
            }
            walk_tree_for_stat(real_root, &target_path, &rel_slash, visited_dirs, entries)?;
            continue;
        }
        if !target_meta.is_file() {
            continue;
        }
        entries.push((
            rel_slash,
            target_meta.len(),
            meta_mtime_nanos(&target_meta),
            metadata_is_executable(&target_meta),
        ));
    }
    Ok(())
}

/// 单次遍历并读取每个文件一次，同时计算目录指纹、`TreeHashResult` 与审计字节映射。
pub fn scan_skill_dir_single_pass(
    root_dir: &Path,
    max_audit_bytes: usize,
) -> Result<SkillDirSinglePass, SkillError> {
    let real_root = fs::canonicalize(root_dir)?;
    if !fs::metadata(&real_root)?.is_dir() {
        return Err(SkillError::InvalidSpec(format!(
            "技能路径不是目录: {}",
            root_dir.display()
        )));
    }

    let mut collected: Vec<(SkillFileEntry, usize, u64, u128)> = Vec::new();
    let mut audit_files: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    let mut visited_dirs: HashSet<PathBuf> = HashSet::with_capacity(8);
    visited_dirs.insert(real_root.clone());

    walk_tree_single_pass(
        &real_root,
        &real_root,
        "",
        max_audit_bytes,
        &mut visited_dirs,
        &mut collected,
        &mut audit_files,
    )?;

    collected.sort_by(|a, b| a.0.path.cmp(&b.0.path));

    let mut tree_hasher = Sha256::new();
    let mut stat_hasher = Sha256::new();
    let mut line_buf = String::with_capacity(128);
    let mut files = Vec::with_capacity(collected.len());
    let mut total_bytes: i64 = 0;

    for (entry, norm_len, raw_len, mtime_ns) in collected {
        let f_sha = entry.sha256.as_deref().unwrap_or("");
        line_buf.clear();
        if let Err(err) = writeln!(line_buf, "F {} {} {}", entry.path, norm_len, f_sha) {
            return Err(SkillError::InvalidSpec(format!("构造树哈希行失败: {err}")));
        }
        tree_hasher.update(line_buf.as_bytes());
        line_buf.clear();
        if let Err(err) = writeln!(
            line_buf,
            "S {} {} {} {}",
            entry.path, raw_len, mtime_ns, entry.is_executable
        ) {
            return Err(SkillError::InvalidSpec(format!("构造目录指纹行失败: {err}")));
        }
        stat_hasher.update(line_buf.as_bytes());
        total_bytes = total_bytes.saturating_add(entry.size);
        files.push(entry);
    }

    Ok(SkillDirSinglePass {
        real_root,
        stat_fp: hex::encode(stat_hasher.finalize()),
        tree: TreeHashResult {
            tree_sha256: hex::encode(tree_hasher.finalize()),
            file_count: files.len(),
            total_bytes,
            files,
        },
        audit_files,
    })
}

#[expect(
    clippy::too_many_arguments,
    reason = "单次遍历读盘内部递归状态显式传参，避免额外堆结构体分配"
)]
fn walk_tree_single_pass(
    real_root: &Path,
    cur_dir: &Path,
    rel_prefix: &str,
    max_audit_bytes: usize,
    visited_dirs: &mut HashSet<PathBuf>,
    collected: &mut Vec<(SkillFileEntry, usize, u64, u128)>,
    audit_files: &mut BTreeMap<String, Vec<u8>>,
) -> Result<(), SkillError> {
    let entries = fs::read_dir(cur_dir)?;
    for entry_res in entries {
        let ent = entry_res?;
        let name_os = ent.file_name();
        let name = name_os.to_string_lossy();
        if should_exclude_entry_name(&name) {
            continue;
        }
        let full_path = cur_dir.join(&name_os);
        let rel_slash = if rel_prefix.is_empty() {
            name.into_owned()
        } else {
            format!("{rel_prefix}/{name}")
        };

        let lmeta = fs::symlink_metadata(&full_path)?;
        let (target_path, target_meta) = if is_symlink_or_reparse(&lmeta) {
            let resolved = fs::canonicalize(&full_path).map_err(|err| {
                SkillError::ArchiveUnsafe(format!(
                    "符号链接无法解析或损坏 ({rel_slash}): {err}"
                ))
            })?;
            if !is_path_within_root(real_root, &resolved) {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "符号链接逃逸出技能根目录: {rel_slash} -> {}",
                    resolved.display()
                )));
            }
            let rmeta = fs::metadata(&resolved).map_err(|err| {
                SkillError::ArchiveUnsafe(format!(
                    "符号链接目标不可访问 ({rel_slash}): {err}"
                ))
            })?;
            (resolved, rmeta)
        } else {
            (full_path, lmeta)
        };

        if target_meta.is_dir() {
            let canon_dir = fs::canonicalize(&target_path)?;
            if !visited_dirs.insert(canon_dir) {
                continue;
            }
            walk_tree_single_pass(
                real_root,
                &target_path,
                &rel_slash,
                max_audit_bytes,
                visited_dirs,
                collected,
                audit_files,
            )?;
            continue;
        }
        if !target_meta.is_file() {
            continue;
        }

        let raw = fs::read(&target_path)?;
        let (norm, is_bin) = normalize_file_content_for_hash(&raw);
        let hex_sum = sha256_hex(norm.as_ref());
        let is_exec = metadata_is_executable(&target_meta);
        let mode_str = if is_exec { "0755" } else { "0644" };
        let norm_len = norm.len();
        let size_i64 = i64::try_from(norm_len).unwrap_or(i64::MAX);
        let audit_slice = if raw.len() > max_audit_bytes {
            raw.get(..max_audit_bytes).unwrap_or(&raw).to_vec()
        } else {
            raw
        };
        audit_files.insert(rel_slash.clone(), audit_slice);

        collected.push((
            SkillFileEntry {
                path: rel_slash,
                size: size_i64,
                sha256: Some(hex_sum),
                mode: Some(mode_str.to_owned()),
                is_executable: is_exec,
                is_binary: is_bin,
            },
            norm_len,
            target_meta.len(),
            meta_mtime_nanos(&target_meta),
        ));
    }
    Ok(())
}

/// 当前 UTC 毫秒时间戳。
pub fn now_epoch_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|d| i64::try_from(d.as_millis()).ok())
        .unwrap_or(0)
}

/// 判断单个目录项名是否应从技能哈希、打包与审计中排除。
pub fn should_exclude_entry_name(name: &str) -> bool {
    matches!(
        name,
        ".git"
            | "__pycache__"
            | ".DS_Store"
            | SKILL_TRACKED_MANIFEST_FILENAME
            | SKILL_QINGYA_MANIFEST_FILENAME
    )
}

/// 判断以正斜杠分隔的相对路径中是否包含应排除的目录或文件段。
pub fn should_exclude_rel_path(rel_slash: &str) -> bool {
    let normalized = rel_slash.replace('\\', "/");
    let trimmed = normalized.trim_matches('/');
    if trimmed.is_empty() || trimmed == "." {
        return false;
    }
    trimmed.split('/').any(should_exclude_entry_name)
}

/// 判断字节切片是否为二进制内容：包含 NUL 字节或非合法 UTF-8 均按二进制原样处理。
pub fn is_binary_content(data: &[u8]) -> bool {
    if data.is_empty() {
        return false;
    }
    if data.contains(&0_u8) {
        return true;
    }
    std::str::from_utf8(data).is_err()
}

/// 将文本中的 Windows `CRLF` 统一规范为 `LF`，保证跨平台签出目录的 `TreeSHA256` 一致。
pub fn normalize_text_crlf(data: &[u8]) -> Cow<'_, [u8]> {
    if !data.windows(2).any(|w| w == b"\r\n") {
        return Cow::Borrowed(data);
    }
    let mut out = Vec::with_capacity(data.len());
    let mut idx = 0;
    while idx < data.len() {
        let cur = data.get(idx).copied();
        let next = data.get(idx + 1).copied();
        if cur == Some(b'\r') && next == Some(b'\n') {
            out.push(b'\n');
            idx += 2;
        } else if let Some(b) = cur {
            out.push(b);
            idx += 1;
        } else {
            break;
        }
    }
    Cow::Owned(out)
}

/// 对文本文件规范化 `CRLF -> LF`，对二进制文件保持原始字节不变。
pub fn normalize_file_content_for_hash(data: &[u8]) -> (Cow<'_, [u8]>, bool) {
    if is_binary_content(data) {
        return (Cow::Borrowed(data), true);
    }
    (normalize_text_crlf(data), false)
}

/// 计算字节切片的小写十六进制 SHA-256。
pub fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    hex::encode(digest)
}

/// 保留普通文件可执行位（`0755` / `0644`），剥离 setuid/setgid/sticky 与全局可写位。
pub fn safe_unix_file_mode(mode: u32) -> u32 {
    if mode & 0o111 != 0 {
        0o755
    } else {
        0o644
    }
}

/// 判断字节是否为 Windows 盘符前缀（如 `C:`）。
pub fn has_windows_drive_prefix(s: &str) -> bool {
    let bytes = s.as_bytes();
    matches!(
        (bytes.first(), bytes.get(1)),
        (Some(b), Some(b':')) if b.is_ascii_alphabetic()
    )
}

/// 校验并规范化归档/目录树内的相对路径，硬阻断绝对路径、UNC、Windows 盘符、NUL 与 `..` 穿越。
pub fn sanitize_archive_rel_path(raw: &str) -> Result<String, SkillError> {
    if raw.is_empty() {
        return Err(SkillError::ArchiveUnsafe("归档路径为空".to_owned()));
    }
    if raw.contains('\0') {
        return Err(SkillError::ArchiveUnsafe(format!(
            "归档路径包含非法 NUL 字节: {raw:?}"
        )));
    }
    if raw.starts_with('/') || raw.starts_with('\\') {
        return Err(SkillError::ArchiveUnsafe(format!(
            "归档包含绝对或 UNC 路径: {raw:?}"
        )));
    }
    if has_windows_drive_prefix(raw) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "归档包含 Windows 盘符路径: {raw:?}"
        )));
    }

    let normalized = raw.replace('\\', "/");
    let mut clean_parts: Vec<&str> = Vec::new();
    for seg in normalized.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return Err(SkillError::ArchiveUnsafe(format!(
                "归档路径包含父级目录穿越 (..): {raw:?}"
            )));
        }
        if has_windows_drive_prefix(seg) {
            return Err(SkillError::ArchiveUnsafe(format!(
                "归档路径段包含 Windows 盘符前缀: {raw:?}"
            )));
        }
        clean_parts.push(seg);
    }

    if clean_parts.is_empty() {
        return Err(SkillError::ArchiveUnsafe(format!(
            "归档路径规范化后为空: {raw:?}"
        )));
    }
    Ok(clean_parts.join("/"))
}

/// 检查 `candidate` 是否严格位于 `root` 内部（含 `root` 本身）。
pub fn is_path_within_root(root: &Path, candidate: &Path) -> bool {
    let Ok(rel) = candidate.strip_prefix(root) else {
        return false;
    };
    !rel.components().any(|c| matches!(c, Component::ParentDir))
}

/// 判断目录项元数据是否为符号链接或 Windows 重解析点（如 NTFS Junction）。
pub fn is_symlink_or_reparse(meta: &fs::Metadata) -> bool {
    if meta.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        // FILE_ATTRIBUTE_REPARSE_POINT (0x0400) 用于识别 Windows NTFS Junction 等重解析点。
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
        if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return true;
        }
    }
    false
}

/// 获取元数据中的可执行标志（Unix 检查 `0o111`，Windows 固定返回 `false`）。
pub fn metadata_is_executable(meta: &fs::Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        let _ = meta;
        false
    }
}

/// 计算技能目录树的确定性 `TreeSHA256`：
/// 1. 排除 `.git`、`__pycache__`、`.DS_Store`、`.agent-status-skill.json`、`.qingya-skill.json`；
/// 2. 文本文件统一将 `CRLF` 规范为 `LF`，二进制文件保留原始字节；
/// 3. 按 UTF-8 正斜杠相对路径严格升序喂入 `F <path> <len> <sha256>\n`；
/// 4. 任何逃逸出根目录或损坏的符号链接立即硬报错（`SkillError::ArchiveUnsafe`）。
pub fn compute_tree_sha256(root_dir: &Path) -> Result<TreeHashResult, SkillError> {
    let real_root = fs::canonicalize(root_dir)?;
    if !fs::metadata(&real_root)?.is_dir() {
        return Err(SkillError::InvalidSpec(format!(
            "技能路径不是目录: {}",
            root_dir.display()
        )));
    }

    let mut collected: Vec<(SkillFileEntry, usize)> = Vec::new();
    let mut visited_dirs: HashSet<PathBuf> = HashSet::with_capacity(8);
    visited_dirs.insert(real_root.clone());

    walk_tree_for_hash(&real_root, &real_root, "", &mut visited_dirs, &mut collected)?;

    collected.sort_by(|a, b| a.0.path.cmp(&b.0.path));

    let mut tree_hasher = Sha256::new();
    let mut line_buf = String::with_capacity(128);
    let mut files = Vec::with_capacity(collected.len());
    let mut total_bytes: i64 = 0;

    for (entry, norm_len) in collected {
        let f_sha = entry.sha256.as_deref().unwrap_or("");
        line_buf.clear();
        if let Err(err) = writeln!(line_buf, "F {} {} {}", entry.path, norm_len, f_sha) {
            return Err(SkillError::InvalidSpec(format!("构造树哈希行失败: {err}")));
        }
        tree_hasher.update(line_buf.as_bytes());
        total_bytes = total_bytes.saturating_add(entry.size);
        files.push(entry);
    }

    Ok(TreeHashResult {
        tree_sha256: hex::encode(tree_hasher.finalize()),
        file_count: files.len(),
        total_bytes,
        files,
    })
}

fn walk_tree_for_hash(
    real_root: &Path,
    cur_dir: &Path,
    rel_prefix: &str,
    visited_dirs: &mut HashSet<PathBuf>,
    collected: &mut Vec<(SkillFileEntry, usize)>,
) -> Result<(), SkillError> {
    let entries = fs::read_dir(cur_dir)?;
    for entry_res in entries {
        let ent = entry_res?;
        let name_os = ent.file_name();
        let name = name_os.to_string_lossy();
        if should_exclude_entry_name(&name) {
            continue;
        }
        let full_path = cur_dir.join(&name_os);
        let rel_slash = if rel_prefix.is_empty() {
            name.into_owned()
        } else {
            format!("{rel_prefix}/{name}")
        };

        let lmeta = fs::symlink_metadata(&full_path)?;
        let (target_path, target_meta) = if is_symlink_or_reparse(&lmeta) {
            let resolved = fs::canonicalize(&full_path).map_err(|err| {
                SkillError::ArchiveUnsafe(format!(
                    "符号链接无法解析或损坏 ({rel_slash}): {err}"
                ))
            })?;
            if !is_path_within_root(real_root, &resolved) {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "符号链接逃逸出技能根目录: {rel_slash} -> {}",
                    resolved.display()
                )));
            }
            let rmeta = fs::metadata(&resolved).map_err(|err| {
                SkillError::ArchiveUnsafe(format!(
                    "符号链接目标不可访问 ({rel_slash}): {err}"
                ))
            })?;
            (resolved, rmeta)
        } else {
            (full_path, lmeta)
        };

        if target_meta.is_dir() {
            let canon_dir = fs::canonicalize(&target_path)?;
            if !visited_dirs.insert(canon_dir) {
                continue;
            }
            walk_tree_for_hash(real_root, &target_path, &rel_slash, visited_dirs, collected)?;
            continue;
        }

        if !target_meta.is_file() {
            continue;
        }

        let raw = fs::read(&target_path)?;
        let (norm, is_bin) = normalize_file_content_for_hash(&raw);
        let hex_sum = sha256_hex(norm.as_ref());
        let is_exec = metadata_is_executable(&target_meta);
        let mode_str = if is_exec { "0755" } else { "0644" };
        let norm_len = norm.len();
        let size_i64 = i64::try_from(norm_len).unwrap_or(i64::MAX);

        collected.push((
            SkillFileEntry {
                path: rel_slash,
                size: size_i64,
                sha256: Some(hex_sum),
                mode: Some(mode_str.to_owned()),
                is_executable: is_exec,
                is_binary: is_bin,
            },
            norm_len,
        ));
    }
    Ok(())
}

/// 对内存中的相对路径文件映射计算与 `compute_tree_sha256` 完全等价的确定性树哈希。
pub fn compute_tree_sha256_from_files(
    files: &BTreeMap<String, Vec<u8>>,
) -> Result<String, SkillError> {
    let mut cleaned: BTreeMap<String, &[u8]> = BTreeMap::new();
    for (raw_path, data) in files {
        let rel = sanitize_archive_rel_path(raw_path)?;
        if should_exclude_rel_path(&rel) {
            continue;
        }
        cleaned.insert(rel, data.as_slice());
    }

    let mut tree_hasher = Sha256::new();
    let mut line_buf = String::with_capacity(128);
    for (rel, raw) in cleaned {
        let (norm, _is_bin) = normalize_file_content_for_hash(raw);
        let f_sha = sha256_hex(norm.as_ref());
        line_buf.clear();
        if let Err(err) = writeln!(line_buf, "F {} {} {}", rel, norm.len(), f_sha) {
            return Err(SkillError::InvalidSpec(format!("构造树哈希行失败: {err}")));
        }
        tree_hasher.update(line_buf.as_bytes());
    }
    Ok(hex::encode(tree_hasher.finalize()))
}

/// 将任意名称规范化为合法技能 slug（失败返回空串）。
pub fn slugify_skill_name(raw: &str) -> String {
    let s = raw.trim().to_ascii_lowercase();
    if s.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(s.len().min(64));
    let mut last_dash = false;
    for ch in s.chars() {
        if out.len() >= 64 {
            break;
        }
        if ch.is_ascii_lowercase() || ch.is_ascii_digit() {
            out.push(ch);
            last_dash = false;
        } else if matches!(ch, '-' | '_' | ' ' | '.' | '/') && !out.is_empty() && !last_dash {
            out.push('-');
            last_dash = true;
        }
    }
    let trimmed = out.trim_matches(|c| c == '-' || c == '_');
    let capped = if trimmed.len() > 64 {
        trimmed
            .get(..64)
            .unwrap_or(trimmed)
            .trim_matches(|c| c == '-' || c == '_')
    } else {
        trimmed
    };
    if is_valid_skill_slug(capped) {
        capped.to_owned()
    } else {
        String::new()
    }
}

/// 按 UTF-8 字符边界安全截断字符串到 `max_bytes` 以内，返回 `(截断结果, 是否截断)`。
pub fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> (String, bool) {
    if max_bytes == 0 || s.len() <= max_bytes {
        return (s.to_owned(), false);
    }
    let mut cut = max_bytes;
    while cut > 0 && !s.is_char_boundary(cut) {
        cut -= 1;
    }
    let prefix = s.get(..cut).unwrap_or("");
    (prefix.to_owned(), true)
}

/// 生成随机十六进制短后缀（基于 CSPRNG）。
pub fn random_hex(num_bytes: usize) -> String {
    use rand::RngCore;
    let mut buf = vec![0_u8; num_bytes];
    rand::rngs::OsRng.fill_bytes(&mut buf);
    hex::encode(buf)
}
