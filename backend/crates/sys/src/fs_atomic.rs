use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::error::SysError;

pub const MAX_SYMLINK_HOPS: usize = 16;

static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// 最多跟随 16 跳符号链接定位真实落盘路径，防止原子重命名把用户建立的配置文件软链接覆盖成普通文件。
pub fn resolve_atomic_target(target_path: &Path) -> Result<PathBuf, SysError> {
    let mut cur = target_path.to_path_buf();
    let mut visited: HashSet<PathBuf> = HashSet::with_capacity(4);

    for hop in 0..=MAX_SYMLINK_HOPS {
        if !visited.insert(cur.clone()) {
            return Err(SysError::SymlinkLoop(target_path.to_path_buf()));
        }

        let meta = match fs::symlink_metadata(&cur) {
            Ok(m) => m,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(cur),
            Err(err) => {
                return Err(SysError::Io {
                    context: "symlink_metadata",
                    source: err,
                });
            }
        };

        if !meta.file_type().is_symlink() {
            return Ok(cur);
        }
        if hop == MAX_SYMLINK_HOPS {
            return Err(SysError::SymlinkDepthExceeded {
                path: target_path.to_path_buf(),
                max_hops: MAX_SYMLINK_HOPS,
            });
        }

        let link_target = fs::read_link(&cur).map_err(|err| SysError::Io {
            context: "read_link",
            source: err,
        })?;
        cur = if link_target.is_absolute() {
            link_target
        } else if let Some(parent) = cur.parent() {
            parent.join(link_target)
        } else {
            link_target
        };
    }

    Err(SysError::SymlinkDepthExceeded {
        path: target_path.to_path_buf(),
        max_hops: MAX_SYMLINK_HOPS,
    })
}

/// 以同目录临时文件 + `sync_all` + 原子 `rename` 方式安全写文件（新建文件默认 `0600`，既有文件保留原权限）。
pub fn write_atomic(target_path: &Path, data: &[u8]) -> Result<(), SysError> {
    write_atomic_mode(target_path, data, 0o600)
}

/// 带默认 Unix 权限位的同目录原子写文件。
pub fn write_atomic_mode(
    target_path: &Path,
    data: &[u8],
    default_unix_mode: u32,
) -> Result<(), SysError> {
    let resolved = resolve_atomic_target(target_path)?;
    let parent = resolved
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));

    fs::create_dir_all(parent).map_err(|err| SysError::Io {
        context: "create_dir_all",
        source: err,
    })?;

    #[cfg(unix)]
    let effective_mode = {
        use std::os::unix::fs::PermissionsExt;
        match fs::metadata(&resolved) {
            Ok(meta) => {
                if meta.is_dir() {
                    return Err(SysError::TargetIsDirectory(resolved));
                }
                let perm = meta.permissions().mode() & 0o777;
                if perm == 0 {
                    default_unix_mode
                } else {
                    perm
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => default_unix_mode,
            Err(err) => {
                return Err(SysError::Io {
                    context: "stat_target",
                    source: err,
                });
            }
        }
    };

    #[cfg(not(unix))]
    {
        let _ = default_unix_mode;
        if let Ok(meta) = fs::metadata(&resolved) {
            if meta.is_dir() {
                return Err(SysError::TargetIsDirectory(resolved));
            }
        }
    }

    let base_name = resolved
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("atomic");
    let (tmp_path, mut file) = create_sibling_temp_file(parent, base_name)?;

    let write_res = (|| -> Result<(), std::io::Error> {
        file.write_all(data)?;
        file.sync_all()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            file.set_permissions(fs::Permissions::from_mode(effective_mode))?;
        }
        drop(file);
        fs::rename(&tmp_path, &resolved)?;
        Ok(())
    })();

    if let Err(err) = write_res {
        if let Err(_rm_err) = fs::remove_file(&tmp_path) {
            // 临时文件若尚未落盘或已被清理可安全忽略
        }
        return Err(SysError::Io {
            context: "write_and_rename_atomic",
            source: err,
        });
    }

    #[cfg(unix)]
    if let Ok(dir_file) = File::open(parent) {
        if let Err(_sync_err) = dir_file.sync_all() {
            // 部分虚拟文件系统不支持目录句柄 fsync，不影响已完成的 rename 原子性
        }
    }

    Ok(())
}

fn create_sibling_temp_file(dir: &Path, base_name: &str) -> Result<(PathBuf, File), SysError> {
    let pid = std::process::id();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0_u128, |d| d.as_nanos());

    for attempt in 0_u64..16 {
        let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp_name = format!(".{base_name}.tmp.{pid}.{nanos:x}.{seq:x}.{attempt}");
        let candidate = dir.join(tmp_name);
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        match opts.open(&candidate) {
            Ok(file) => return Ok((candidate, file)),
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(err) => {
                return Err(SysError::Io {
                    context: "create_temp_file",
                    source: err,
                });
            }
        }
    }
    Err(SysError::TempFileExhausted(dir.to_path_buf()))
}
