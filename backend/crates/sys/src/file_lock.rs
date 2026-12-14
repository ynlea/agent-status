use std::fs::{self, File, OpenOptions};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use crate::error::SysError;

/// 跨进程排他文件锁守卫，析构时自动释放内核锁句柄。
#[derive(Debug)]
pub struct FileLock {
    file: File,
    path: PathBuf,
}

impl FileLock {
    /// 非阻塞尝试获取跨进程排他锁；若已被其他进程持有则返回 `Ok(None)`。
    pub fn try_acquire_exclusive(lock_path: &Path) -> Result<Option<Self>, SysError> {
        if let Some(parent) = lock_path.parent().filter(|p| !p.as_os_str().is_empty()) {
            fs::create_dir_all(parent).map_err(|err| SysError::Io {
                context: "create_lock_parent_dir",
                source: err,
            })?;
        }

        let mut opts = OpenOptions::new();
        opts.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }

        let file = opts.open(lock_path).map_err(|err| SysError::Io {
            context: "open_lock_file",
            source: err,
        })?;

        if platform::try_lock_exclusive(&file)? {
            Ok(Some(Self {
                file,
                path: lock_path.to_path_buf(),
            }))
        } else {
            Ok(None)
        }
    }

    /// 在给定超时时间内轮询获取跨进程排他锁，超时返回 `SysError::LockContended`。
    pub fn acquire_exclusive(lock_path: &Path, timeout: Duration) -> Result<Self, SysError> {
        let deadline = Instant::now() + timeout;
        let mut backoff = Duration::from_millis(5);
        loop {
            if let Some(guard) = Self::try_acquire_exclusive(lock_path)? {
                return Ok(guard);
            }
            let now = Instant::now();
            if now >= deadline {
                return Err(SysError::LockContended(lock_path.to_path_buf()));
            }
            let remaining = deadline.saturating_duration_since(now);
            std::thread::sleep(backoff.min(remaining));
            backoff = (backoff * 2).min(Duration::from_millis(50));
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for FileLock {
    fn drop(&mut self) {
        platform::unlock_best_effort(&self.file);
    }
}

#[cfg(unix)]
mod platform {
    use std::fs::File;
    use std::os::fd::AsRawFd;

    use crate::error::SysError;

    pub(super) fn try_lock_exclusive(file: &File) -> Result<bool, SysError> {
        let fd = file.as_raw_fd();
        // SAFETY: `fd` 来自当前存活的 `File` 引用，`flock` 仅带 `LOCK_EX | LOCK_NB` 修改内核文件表锁状态。
        #[expect(unsafe_code, reason = "调用 POSIX flock 获取非阻塞跨进程排他文件锁")]
        let rc = unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) };
        if rc == 0 {
            return Ok(true);
        }
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::WouldBlock
            || err.raw_os_error() == Some(libc::EWOULDBLOCK)
            || err.raw_os_error() == Some(libc::EAGAIN)
        {
            Ok(false)
        } else {
            Err(SysError::Io {
                context: "flock_exclusive_nb",
                source: err,
            })
        }
    }

    pub(super) fn unlock_best_effort(file: &File) {
        let fd = file.as_raw_fd();
        // SAFETY: `fd` 在 `Drop` 执行期间仍然有效，解锁后文件描述符紧接着正常关闭。
        #[expect(unsafe_code, reason = "调用 POSIX flock 显式释放跨进程排他文件锁")]
        let _ = unsafe { libc::flock(fd, libc::LOCK_UN) };
    }
}

#[cfg(windows)]
mod platform {
    use std::fs::File;
    use std::os::windows::io::AsRawHandle;

    use windows_sys::Win32::Foundation::{ERROR_IO_PENDING, ERROR_LOCK_VIOLATION, HANDLE};
    use windows_sys::Win32::Storage::FileSystem::{
        LockFileEx, UnlockFileEx, LOCKFILE_EXCLUSIVE_LOCK, LOCKFILE_FAIL_IMMEDIATELY,
    };
    use windows_sys::Win32::System::IO::OVERLAPPED;

    use crate::error::SysError;

    pub(super) fn try_lock_exclusive(file: &File) -> Result<bool, SysError> {
        let handle = file.as_raw_handle() as HANDLE;
        // SAFETY: `OVERLAPPED` 为纯整数与指针构成的 C 结构，全零初始化符合 Win32 同步文件区间锁约定；`handle` 为有效打开句柄。
        #[expect(unsafe_code, reason = "调用 Win32 LockFileEx 获取非阻塞排他文件锁")]
        let ok = unsafe {
            let mut overlapped: OVERLAPPED = core::mem::zeroed();
            LockFileEx(
                handle,
                LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
                0,
                1,
                0,
                &mut overlapped,
            )
        };
        if ok != 0 {
            return Ok(true);
        }
        let err = std::io::Error::last_os_error();
        let raw = err.raw_os_error().and_then(|c| u32::try_from(c).ok());
        if raw == Some(ERROR_LOCK_VIOLATION) || raw == Some(ERROR_IO_PENDING) {
            Ok(false)
        } else {
            Err(SysError::Io {
                context: "win32_lock_file_ex",
                source: err,
            })
        }
    }

    pub(super) fn unlock_best_effort(file: &File) {
        let handle = file.as_raw_handle() as HANDLE;
        // SAFETY: 与加锁区间一致解锁前 1 字节，`handle` 在 `Drop` 期间保持有效。
        #[expect(unsafe_code, reason = "调用 Win32 UnlockFileEx 释放排他文件锁")]
        unsafe {
            let mut overlapped: OVERLAPPED = core::mem::zeroed();
            let _ = UnlockFileEx(handle, 0, 1, 0, &mut overlapped);
        }
    }
}
