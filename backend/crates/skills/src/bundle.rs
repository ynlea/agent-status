//! 确定性 `<sha256>.tar.gz` 技能打包器与防炸弹、防路径逃逸的 `.tar.gz` / `.zip` 安全解包器。

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::io::{self, Cursor, Read, Write};
use std::path::{Path, PathBuf};

use core_types::skill::{
    SkillBundleMeta, SkillFileEntry, SKILL_DEFAULT_MAX_COMPRESSED_BYTES,
    SKILL_DEFAULT_MAX_FILE_COUNT, SKILL_DEFAULT_MAX_UNCOMPRESSED_BYTES,
};
use flate2::read::GzDecoder;
use flate2::{Compression, GzBuilder};
use sha2::{Digest, Sha256};

use crate::hash::{
    is_path_within_root, is_symlink_or_reparse, metadata_is_executable,
    normalize_file_content_for_hash, now_epoch_ms, safe_unix_file_mode, sanitize_archive_rel_path,
    sha256_hex, should_exclude_entry_name, should_exclude_rel_path,
};
use crate::SkillError;

/// 归档打包与安全解包限额及行为选项。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BundleOptions {
    pub max_compressed_bytes: i64,
    pub max_uncompressed_bytes: i64,
    pub max_file_count: usize,
    /// 为 `true` 时，若归档内全部有效文件位于唯一顶层目录下（如 GitHub zipball），自动剥离该前缀目录。
    pub strip_single_root_dir: bool,
}

impl Default for BundleOptions {
    fn default() -> Self {
        Self {
            max_compressed_bytes: SKILL_DEFAULT_MAX_COMPRESSED_BYTES,
            max_uncompressed_bytes: SKILL_DEFAULT_MAX_UNCOMPRESSED_BYTES,
            max_file_count: SKILL_DEFAULT_MAX_FILE_COUNT,
            strip_single_root_dir: false,
        }
    }
}

impl BundleOptions {
    fn normalized(&self) -> Self {
        let def = Self::default();
        Self {
            max_compressed_bytes: if self.max_compressed_bytes > 0 {
                self.max_compressed_bytes
            } else {
                def.max_compressed_bytes
            },
            max_uncompressed_bytes: if self.max_uncompressed_bytes > 0 {
                self.max_uncompressed_bytes
            } else {
                def.max_uncompressed_bytes
            },
            max_file_count: if self.max_file_count > 0 {
                self.max_file_count
            } else {
                def.max_file_count
            },
            strip_single_root_dir: self.strip_single_root_dir,
        }
    }

    fn max_dirs(&self) -> usize {
        self.max_file_count.saturating_mul(2)
    }

    fn max_total_entries(&self) -> usize {
        self.max_file_count.saturating_mul(4).max(2000)
    }
}

struct PackFileEntry {
    rel_slash: String,
    full_path: PathBuf,
    mode: u32,
}

struct LimitedWriter<W> {
    inner: W,
    written: i64,
    limit: i64,
}

impl<W: Write> Write for LimitedWriter<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let len_i64 = i64::try_from(buf.len()).unwrap_or(i64::MAX);
        if self.written.saturating_add(len_i64) > self.limit {
            return Err(io::Error::other("compressed size exceeds limit"));
        }
        let n = self.inner.write(buf)?;
        self.written = self
            .written
            .saturating_add(i64::try_from(n).unwrap_or(i64::MAX));
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

/// 将技能目录确定性打包为 `.tar.gz` 字节流（`mtime=0, uid=0, gid=0, OS=255`, 权限 `0755/0644`, 路径升序）。
pub fn pack_tar_gz_bytes(
    src_dir: &Path,
    opts: &BundleOptions,
) -> Result<(Vec<u8>, SkillBundleMeta), SkillError> {
    let cfg = opts.normalized();
    let real_root = fs::canonicalize(src_dir)?;
    if !fs::metadata(&real_root)?.is_dir() {
        return Err(SkillError::InvalidSpec(format!(
            "待打包路径不是目录: {}",
            src_dir.display()
        )));
    }

    let mut files: Vec<PackFileEntry> = Vec::new();
    let mut total_uncompressed: i64 = 0;
    walk_pack_dir(
        &real_root,
        "",
        &cfg,
        &mut files,
        &mut total_uncompressed,
    )?;

    files.sort_by(|a, b| a.rel_slash.cmp(&b.rel_slash));

    let compressed_buf = Vec::new();
    let limited = LimitedWriter {
        inner: compressed_buf,
        written: 0,
        limit: cfg.max_compressed_bytes,
    };
    let gz_encoder = GzBuilder::new()
        .mtime(0)
        .operating_system(255)
        .write(limited, Compression::default());
    let mut tar_builder = tar::Builder::new(gz_encoder);

    let mut tree_hasher = Sha256::new();
    let mut line_buf = String::with_capacity(128);
    let mut file_metas = Vec::with_capacity(files.len());
    let mut actual_uncompressed: i64 = 0;

    for f in &files {
        let raw = fs::read(&f.full_path)?;
        let raw_len_i64 = i64::try_from(raw.len()).unwrap_or(i64::MAX);
        actual_uncompressed = actual_uncompressed.saturating_add(raw_len_i64);
        if actual_uncompressed > cfg.max_uncompressed_bytes {
            return Err(SkillError::ArchiveUnsafe(format!(
                "打包总大小超过上限 {} 字节",
                cfg.max_uncompressed_bytes
            )));
        }

        let mut hdr = tar::Header::new_gnu();
        hdr.set_entry_type(tar::EntryType::Regular);
        hdr.set_size(u64::try_from(raw.len()).unwrap_or(u64::MAX));
        hdr.set_mode(f.mode);
        hdr.set_mtime(0);
        hdr.set_uid(0);
        hdr.set_gid(0);
        hdr.set_username("").map_err(SkillError::Io)?;
        hdr.set_groupname("").map_err(SkillError::Io)?;
        tar_builder
            .append_data(&mut hdr, &f.rel_slash, raw.as_slice())
            .map_err(|err| map_limited_io_err(err, cfg.max_compressed_bytes))?;

        let (norm, is_bin) = normalize_file_content_for_hash(&raw);
        let fhex = sha256_hex(norm.as_ref());
        line_buf.clear();
        if let Err(err) = writeln!(line_buf, "F {} {} {}", f.rel_slash, norm.len(), fhex) {
            return Err(SkillError::InvalidSpec(format!("构造树哈希行失败: {err}")));
        }
        tree_hasher.update(line_buf.as_bytes());

        let is_exec = f.mode & 0o111 != 0;
        let mode_str = if is_exec { "0755" } else { "0644" };
        file_metas.push(SkillFileEntry {
            path: f.rel_slash.clone(),
            size: i64::try_from(norm.len()).unwrap_or(i64::MAX),
            sha256: Some(fhex),
            mode: Some(mode_str.to_owned()),
            is_executable: is_exec,
            is_binary: is_bin,
        });
    }

    let gz_encoder = tar_builder
        .into_inner()
        .map_err(|err| map_limited_io_err(err, cfg.max_compressed_bytes))?;
    let limited_out = gz_encoder
        .finish()
        .map_err(|err| map_limited_io_err(err, cfg.max_compressed_bytes))?;
    let compressed_bytes = limited_out.inner;

    let compressed_len = i64::try_from(compressed_bytes.len()).unwrap_or(i64::MAX);
    if compressed_len > cfg.max_compressed_bytes {
        return Err(SkillError::ArchiveUnsafe(format!(
            "压缩归档大小超过上限: {compressed_len} > {}",
            cfg.max_compressed_bytes
        )));
    }

    let archive_sha256 = sha256_hex(&compressed_bytes);
    let tree_sha256 = hex::encode(tree_hasher.finalize());
    let estimated_tokens = core_types::skill::estimate_skill_tokens(&file_metas, actual_uncompressed);
    let meta = SkillBundleMeta {
        sha256: archive_sha256,
        tree_sha256: Some(tree_sha256),
        compressed_bytes: compressed_len,
        uncompressed_bytes: actual_uncompressed,
        file_count: file_metas.len(),
        estimated_tokens,
        files: file_metas,
        created_at_ms: Some(now_epoch_ms()),
    };

    Ok((compressed_bytes, meta))
}

/// 将技能目录确定性打包并原子写入目标 `.tar.gz` 文件（默认 `0600` 权限）。
pub fn pack_tar_gz_file(
    src_dir: &Path,
    dst_path: &Path,
    opts: &BundleOptions,
) -> Result<SkillBundleMeta, SkillError> {
    let (data, meta) = pack_tar_gz_bytes(src_dir, opts)?;
    sys::fs_atomic::write_atomic_mode(dst_path, &data, 0o600)?;
    Ok(meta)
}

fn map_limited_io_err(err: io::Error, limit: i64) -> SkillError {
    if err.to_string().contains("compressed size exceeds limit") {
        SkillError::ArchiveUnsafe(format!("压缩归档大小超过上限 {limit} 字节"))
    } else {
        SkillError::Io(err)
    }
}

fn walk_pack_dir(
    cur_dir: &Path,
    rel_prefix: &str,
    cfg: &BundleOptions,
    files: &mut Vec<PackFileEntry>,
    total_uncompressed: &mut i64,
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
        let clean_rel = sanitize_archive_rel_path(&rel_slash)?;

        let lmeta = fs::symlink_metadata(&full_path)?;
        if is_symlink_or_reparse(&lmeta) {
            return Err(SkillError::ArchiveUnsafe(format!(
                "打包目录包含被阻断的符号链接或重解析点: {clean_rel}"
            )));
        }
        if lmeta.is_dir() {
            walk_pack_dir(&full_path, &clean_rel, cfg, files, total_uncompressed)?;
            continue;
        }
        if !lmeta.is_file() {
            return Err(SkillError::ArchiveUnsafe(format!(
                "打包目录包含非法特殊文件: {clean_rel}"
            )));
        }

        if files.len().saturating_add(1) > cfg.max_file_count {
            return Err(SkillError::ArchiveUnsafe(format!(
                "文件数量超过上限 {}",
                cfg.max_file_count
            )));
        }
        let fsize = i64::try_from(lmeta.len()).unwrap_or(i64::MAX);
        *total_uncompressed = total_uncompressed.saturating_add(fsize);
        if *total_uncompressed > cfg.max_uncompressed_bytes {
            return Err(SkillError::ArchiveUnsafe(format!(
                "解压后总字节数超过上限 {}",
                cfg.max_uncompressed_bytes
            )));
        }
        let mode = if metadata_is_executable(&lmeta) {
            0o755
        } else {
            0o644
        };
        files.push(PackFileEntry {
            rel_slash: clean_rel,
            full_path,
            mode,
        });
    }
    Ok(())
}

/// 按魔数自动识别 `.tar.gz` 或 `.zip` 归档并安全解包到 `dest_dir`。
pub fn unpack_archive_bytes(
    data: &[u8],
    dest_dir: &Path,
    opts: &BundleOptions,
) -> Result<SkillBundleMeta, SkillError> {
    let cfg = opts.normalized();
    let data_len = i64::try_from(data.len()).unwrap_or(i64::MAX);
    if data_len > cfg.max_compressed_bytes {
        return Err(SkillError::ArchiveUnsafe(format!(
            "压缩归档大小超过上限: {data_len} > {}",
            cfg.max_compressed_bytes
        )));
    }
    if matches!((data.first(), data.get(1)), (Some(0x1f), Some(0x8b))) {
        return unpack_tar_gz_bytes(data, dest_dir, &cfg);
    }
    if matches!(
        (data.first(), data.get(1), data.get(2)),
        (Some(b'P'), Some(b'K'), Some(0x03 | 0x05))
    ) {
        return unpack_zip_bytes(data, dest_dir, &cfg);
    }
    Err(SkillError::ArchiveUnsafe(
        "无法识别的技能归档格式（仅支持 .tar.gz 与 .zip）".to_owned(),
    ))
}

struct StagedUnpackEntry {
    rel_path: String,
    mode: u32,
    data: Vec<u8>,
    is_dir: bool,
}

/// 从内存字节流安全解包 `.tar.gz` 到 `dest_dir`（阻断 Tar-Slip、软硬链、特殊设备与 `.git/*` 解压炸弹）。
pub fn unpack_tar_gz_bytes(
    data: &[u8],
    dest_dir: &Path,
    opts: &BundleOptions,
) -> Result<SkillBundleMeta, SkillError> {
    let cfg = opts.normalized();
    let compressed_len = i64::try_from(data.len()).unwrap_or(i64::MAX);
    if compressed_len > cfg.max_compressed_bytes {
        return Err(SkillError::ArchiveUnsafe(format!(
            "压缩归档大小超过上限: {compressed_len} > {}",
            cfg.max_compressed_bytes
        )));
    }

    let archive_sha256 = sha256_hex(data);
    let gz = GzDecoder::new(Cursor::new(data));
    let mut archive = tar::Archive::new(gz);
    let entries = archive
        .entries()
        .map_err(|err| SkillError::ArchiveUnsafe(format!("打开 tar.gz 归档失败: {err}")))?;

    let mut staged: Vec<StagedUnpackEntry> = Vec::new();
    let mut total_uncompressed: i64 = 0;
    // 累计含被排除条目（如 .git/*）在内的全部解压字节，彻底阻断隐藏目录解压炸弹。
    let mut total_decompressed: i64 = 0;
    let mut file_count: usize = 0;
    let mut dir_count: usize = 0;
    let mut total_entries: usize = 0;
    let max_dirs = cfg.max_dirs();
    let max_total_entries = cfg.max_total_entries();

    for entry_res in entries {
        let mut entry = entry_res
            .map_err(|err| SkillError::ArchiveUnsafe(format!("读取 tar 条目头失败: {err}")))?;

        total_entries = total_entries.saturating_add(1);
        if total_entries > max_total_entries {
            return Err(SkillError::ArchiveUnsafe(format!(
                "归档总条目数超过安全上限 {max_total_entries}"
            )));
        }

        let raw_path_bytes = entry.path_bytes();
        let raw_name = std::str::from_utf8(raw_path_bytes.as_ref()).map_err(|_| {
            SkillError::ArchiveUnsafe("归档条目路径包含非法 UTF-8 字节".to_owned())
        })?;
        let entry_type = entry.header().entry_type();

        match entry_type {
            tar::EntryType::Symlink => {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "归档包含被安全策略硬阻断的符号链接: {raw_name}"
                )));
            }
            tar::EntryType::Link => {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "归档包含被安全策略硬阻断的硬链接: {raw_name}"
                )));
            }
            tar::EntryType::Char | tar::EntryType::Block | tar::EntryType::Fifo => {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "归档包含被阻断的设备或特殊文件: {raw_name}"
                )));
            }
            tar::EntryType::XHeader
            | tar::EntryType::XGlobalHeader
            | tar::EntryType::GNULongName
            | tar::EntryType::GNULongLink => continue,
            tar::EntryType::Directory => {
                if is_harmless_root_dir_name(raw_name) {
                    continue;
                }
                let rel = sanitize_archive_rel_path(raw_name)?;
                if should_exclude_rel_path(&rel) {
                    continue;
                }
                dir_count = dir_count.saturating_add(1);
                if dir_count > max_dirs {
                    return Err(SkillError::ArchiveUnsafe(format!(
                        "归档目录数量超过上限 {max_dirs}"
                    )));
                }
                staged.push(StagedUnpackEntry {
                    rel_path: rel,
                    mode: 0o755,
                    data: Vec::new(),
                    is_dir: true,
                });
            }
            tar::EntryType::Regular | tar::EntryType::Continuous => {
                let rel = sanitize_archive_rel_path(raw_name)?;
                let declared_size = entry
                    .header()
                    .size()
                    .map_err(|err| SkillError::ArchiveUnsafe(format!("非法条目长度: {err}")))?;
                let remaining_budget = cfg.max_uncompressed_bytes - total_decompressed;
                if remaining_budget < 0
                    || declared_size > u64::try_from(remaining_budget).unwrap_or(0)
                {
                    return Err(SkillError::ArchiveUnsafe(format!(
                        "归档解压总大小超过上限 {} 字节",
                        cfg.max_uncompressed_bytes
                    )));
                }
                if should_exclude_rel_path(&rel) {
                    // 计入累计解压预算，防止利用 .git/* 构造解压炸弹。
                    let discarded = discard_bounded(&mut entry, remaining_budget)?;
                    total_decompressed = total_decompressed.saturating_add(discarded);
                    continue;
                }
                file_count = file_count.saturating_add(1);
                if file_count > cfg.max_file_count {
                    return Err(SkillError::ArchiveUnsafe(format!(
                        "归档文件数量超过上限 {}",
                        cfg.max_file_count
                    )));
                }
                let payload = read_bounded(&mut entry, remaining_budget)?;
                let payload_len = i64::try_from(payload.len()).unwrap_or(i64::MAX);
                total_decompressed = total_decompressed.saturating_add(payload_len);
                total_uncompressed = total_uncompressed.saturating_add(payload_len);
                let mode = safe_unix_file_mode(entry.header().mode().unwrap_or(0o644));
                staged.push(StagedUnpackEntry {
                    rel_path: rel,
                    mode,
                    data: payload,
                    is_dir: false,
                });
            }
            _ => {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "归档包含不受支持的特殊条目类型: {raw_name}"
                )));
            }
        }
    }

    let strip_prefix = if cfg.strip_single_root_dir {
        detect_single_root_prefix(&staged)
    } else {
        None
    };

    materialize_staged_entries(
        dest_dir,
        staged,
        strip_prefix.as_deref(),
        archive_sha256,
        compressed_len,
        total_uncompressed,
    )
}

/// 从内存字节流安全解包 `.zip` 到 `dest_dir`（阻断 Zip-Slip、Zip Bomb、软链与特殊文件，`.git/*` 同样计入炸弹预算）。
pub fn unpack_zip_bytes(
    data: &[u8],
    dest_dir: &Path,
    opts: &BundleOptions,
) -> Result<SkillBundleMeta, SkillError> {
    let cfg = opts.normalized();
    let compressed_len = i64::try_from(data.len()).unwrap_or(i64::MAX);
    if compressed_len > cfg.max_compressed_bytes {
        return Err(SkillError::ArchiveUnsafe(format!(
            "压缩归档大小超过上限: {compressed_len} > {}",
            cfg.max_compressed_bytes
        )));
    }

    let archive_sha256 = sha256_hex(data);
    let mut archive = zip::ZipArchive::new(Cursor::new(data))
        .map_err(|err| SkillError::ArchiveUnsafe(format!("打开 zip 归档失败: {err}")))?;

    let max_dirs = cfg.max_dirs();
    let max_total_entries = cfg.max_total_entries();
    if archive.len() > max_total_entries {
        return Err(SkillError::ArchiveUnsafe(format!(
            "zip 总条目数超过安全上限 {max_total_entries}"
        )));
    }

    let mut staged: Vec<StagedUnpackEntry> = Vec::new();
    let mut total_uncompressed: i64 = 0;
    let mut total_decompressed: i64 = 0;
    let mut file_count: usize = 0;
    let mut dir_count: usize = 0;

    for idx in 0..archive.len() {
        let mut entry = archive
            .by_index(idx)
            .map_err(|err| SkillError::ArchiveUnsafe(format!("读取 zip 条目失败: {err}")))?;

        let raw_name = entry.name().to_owned();
        if entry.is_symlink() {
            return Err(SkillError::ArchiveUnsafe(format!(
                "zip 归档包含被阻断的符号链接: {raw_name}"
            )));
        }
        if let Some(umode) = entry.unix_mode() {
            let ftype = umode & 0o170_000;
            if ftype == 0o120_000 {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "zip 归档包含被阻断的符号链接: {raw_name}"
                )));
            }
            if matches!(ftype, 0o010_000 | 0o020_000 | 0o060_000 | 0o140_000) {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "zip 归档包含被阻断的特殊设备文件: {raw_name}"
                )));
            }
        }

        let is_dir = entry.is_dir() || raw_name.ends_with('/');
        if is_dir && is_harmless_root_dir_name(&raw_name) {
            continue;
        }
        let rel = sanitize_archive_rel_path(&raw_name)?;

        if is_dir {
            if should_exclude_rel_path(&rel) {
                continue;
            }
            dir_count = dir_count.saturating_add(1);
            if dir_count > max_dirs {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "zip 目录数量超过上限 {max_dirs}"
                )));
            }
            staged.push(StagedUnpackEntry {
                rel_path: rel,
                mode: 0o755,
                data: Vec::new(),
                is_dir: true,
            });
            continue;
        }

        let remaining_budget = cfg.max_uncompressed_bytes - total_decompressed;
        if remaining_budget < 0 || entry.size() > u64::try_from(remaining_budget).unwrap_or(0) {
            return Err(SkillError::ArchiveUnsafe(format!(
                "zip 解压总大小超过上限 {} 字节",
                cfg.max_uncompressed_bytes
            )));
        }

        if should_exclude_rel_path(&rel) {
            // 即使条目被排除（如 .git/*），仍强制计入总解压字节预算以阻断 zip 炸弹。
            let discarded = discard_bounded(&mut entry, remaining_budget)?;
            total_decompressed = total_decompressed.saturating_add(discarded);
            continue;
        }

        file_count = file_count.saturating_add(1);
        if file_count > cfg.max_file_count {
            return Err(SkillError::ArchiveUnsafe(format!(
                "zip 文件数量超过上限 {}",
                cfg.max_file_count
            )));
        }

        let payload = read_bounded(&mut entry, remaining_budget)?;
        let payload_len = i64::try_from(payload.len()).unwrap_or(i64::MAX);
        total_decompressed = total_decompressed.saturating_add(payload_len);
        total_uncompressed = total_uncompressed.saturating_add(payload_len);
        let mode = safe_unix_file_mode(entry.unix_mode().unwrap_or(0o644));
        staged.push(StagedUnpackEntry {
            rel_path: rel,
            mode,
            data: payload,
            is_dir: false,
        });
    }

    let strip_prefix = if cfg.strip_single_root_dir {
        detect_single_root_prefix(&staged)
    } else {
        None
    };

    materialize_staged_entries(
        dest_dir,
        staged,
        strip_prefix.as_deref(),
        archive_sha256,
        compressed_len,
        total_uncompressed,
    )
}

fn detect_single_root_prefix(entries: &[StagedUnpackEntry]) -> Option<String> {
    let mut common: Option<&str> = None;
    let mut saw_file = false;
    for e in entries {
        if e.is_dir {
            continue;
        }
        saw_file = true;
        let (head, _tail) = e.rel_path.split_once('/')?;
        if head.is_empty() {
            return None;
        }
        match common {
            None => common = Some(head),
            Some(prev) if prev != head => return None,
            Some(_) => {}
        }
    }
    if saw_file {
        common.map(str::to_owned)
    } else {
        None
    }
}

fn materialize_staged_entries(
    dest_dir: &Path,
    entries: Vec<StagedUnpackEntry>,
    strip_prefix: Option<&str>,
    archive_sha256: String,
    compressed_bytes: i64,
    uncompressed_bytes: i64,
) -> Result<SkillBundleMeta, SkillError> {
    fs::create_dir_all(dest_dir)?;
    let real_dest = fs::canonicalize(dest_dir)?;

    let mut file_map: BTreeMap<String, (u32, Vec<u8>)> = BTreeMap::new();
    let mut dirs: Vec<String> = Vec::new();

    for e in entries {
        let rel = match strip_prefix {
            Some(prefix) => {
                if e.rel_path == prefix {
                    continue;
                }
                let prefix_slash = format!("{prefix}/");
                e.rel_path
                    .strip_prefix(&prefix_slash)
                    .unwrap_or(&e.rel_path)
                    .to_owned()
            }
            None => e.rel_path,
        };
        let clean_rel = sanitize_archive_rel_path(&rel)?;
        if should_exclude_rel_path(&clean_rel) {
            continue;
        }
        if e.is_dir {
            dirs.push(clean_rel);
        } else {
            file_map.insert(clean_rel, (safe_unix_file_mode(e.mode), e.data));
        }
    }

    for d in dirs {
        let target_dir = resolve_safe_dest_path(&real_dest, &d)?;
        ensure_no_symlink_ancestor(&real_dest, &d)?;
        fs::create_dir_all(&target_dir)?;
    }

    let mut tree_hasher = Sha256::new();
    let mut line_buf = String::with_capacity(128);
    let mut file_metas = Vec::with_capacity(file_map.len());

    for (rel, (mode, data)) in file_map {
        let target_path = resolve_safe_dest_path(&real_dest, &rel)?;
        ensure_no_symlink_ancestor(&real_dest, &rel)?;

        if let Some(parent_dir) = target_path.parent() {
            fs::create_dir_all(parent_dir)?;
            let real_parent = fs::canonicalize(parent_dir)?;
            if !is_path_within_root(&real_dest, &real_parent) {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "父目录经符号链接逃逸目标根目录: {rel}"
                )));
            }
        }

        if let Ok(lmeta) = fs::symlink_metadata(&target_path) {
            if is_symlink_or_reparse(&lmeta) {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "拒绝经既有符号链接覆写文件: {rel}"
                )));
            }
        }

        fs::write(&target_path, &data)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if let Err(err) = fs::set_permissions(&target_path, fs::Permissions::from_mode(mode)) {
                tracing::debug!(path = %target_path.display(), error = %err, "解包文件设置 Unix 权限位失败");
            }
        }

        let (norm, is_bin) = normalize_file_content_for_hash(&data);
        let fhex = sha256_hex(norm.as_ref());
        line_buf.clear();
        if let Err(err) = writeln!(line_buf, "F {} {} {}", rel, norm.len(), fhex) {
            return Err(SkillError::InvalidSpec(format!("构造树哈希行失败: {err}")));
        }
        tree_hasher.update(line_buf.as_bytes());

        let is_exec = mode & 0o111 != 0;
        let mode_str = if is_exec { "0755" } else { "0644" };
        file_metas.push(SkillFileEntry {
            path: rel,
            size: i64::try_from(norm.len()).unwrap_or(i64::MAX),
            sha256: Some(fhex),
            mode: Some(mode_str.to_owned()),
            is_executable: is_exec,
            is_binary: is_bin,
        });
    }

    let estimated_tokens = core_types::skill::estimate_skill_tokens(&file_metas, uncompressed_bytes);
    Ok(SkillBundleMeta {
        sha256: archive_sha256,
        tree_sha256: Some(hex::encode(tree_hasher.finalize())),
        compressed_bytes,
        uncompressed_bytes,
        file_count: file_metas.len(),
        estimated_tokens,
        files: file_metas,
        created_at_ms: Some(now_epoch_ms()),
    })
}

fn resolve_safe_dest_path(real_dest: &Path, clean_rel: &str) -> Result<PathBuf, SkillError> {
    let mut candidate = real_dest.to_path_buf();
    for seg in clean_rel.split('/') {
        candidate.push(seg);
    }
    if !is_path_within_root(real_dest, &candidate) || candidate == real_dest {
        return Err(SkillError::ArchiveUnsafe(format!(
            "目标解包路径越界: {clean_rel:?}"
        )));
    }
    Ok(candidate)
}

/// 在创建子目录前逐段检验已存在的祖先路径，防止沿外部符号链接在根目录外落盘。
fn ensure_no_symlink_ancestor(real_dest: &Path, clean_rel: &str) -> Result<(), SkillError> {
    let mut cur = real_dest.to_path_buf();
    for seg in clean_rel.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        cur.push(seg);
        match fs::symlink_metadata(&cur) {
            Ok(lmeta) => {
                if is_symlink_or_reparse(&lmeta) {
                    return Err(SkillError::ArchiveUnsafe(format!(
                        "目标目录中已存在符号链接或重解析点组件: {clean_rel:?}"
                    )));
                }
                let resolved = fs::canonicalize(&cur).map_err(|err| {
                    SkillError::ArchiveUnsafe(format!(
                        "无法校验目标路径组件 {clean_rel:?}: {err}"
                    ))
                })?;
                if !is_path_within_root(real_dest, &resolved) {
                    return Err(SkillError::ArchiveUnsafe(format!(
                        "目标路径组件解析后越界: {clean_rel:?}"
                    )));
                }
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(err) => return Err(SkillError::Io(err)),
        }
    }
    Ok(())
}

fn is_harmless_root_dir_name(raw: &str) -> bool {
    matches!(raw, "." | "./" | ".\\")
}

fn read_bounded<R: Read>(reader: &mut R, limit: i64) -> Result<Vec<u8>, SkillError> {
    if limit < 0 {
        return Err(SkillError::ArchiveUnsafe(
            "归档解压总大小超过上限".to_owned(),
        ));
    }
    let limit_u64 = u64::try_from(limit).unwrap_or(0);
    let mut out = Vec::new();
    reader
        .take(limit_u64.saturating_add(1))
        .read_to_end(&mut out)
        .map_err(|err| SkillError::ArchiveUnsafe(format!("读取归档条目失败: {err}")))?;
    if u64::try_from(out.len()).unwrap_or(u64::MAX) > limit_u64 {
        return Err(SkillError::ArchiveUnsafe(format!(
            "归档解压总大小超过上限 {limit} 字节"
        )));
    }
    Ok(out)
}

fn discard_bounded<R: Read>(reader: &mut R, limit: i64) -> Result<i64, SkillError> {
    if limit < 0 {
        return Err(SkillError::ArchiveUnsafe(
            "归档解压总大小超过上限".to_owned(),
        ));
    }
    let limit_u64 = u64::try_from(limit).unwrap_or(0);
    let copied = io::copy(&mut reader.take(limit_u64.saturating_add(1)), &mut io::sink())
        .map_err(|err| SkillError::ArchiveUnsafe(format!("扫描归档条目失败: {err}")))?;
    if copied > limit_u64 {
        return Err(SkillError::ArchiveUnsafe(format!(
            "归档解压总大小（含跳过条目）超过上限 {limit} 字节"
        )));
    }
    Ok(i64::try_from(copied).unwrap_or(i64::MAX))
}
