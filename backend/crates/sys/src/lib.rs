//! 跨系统（`Unix` / `Windows`）底层原语封装：进程存活探测、符号链接安全的同目录原子写入、跨进程文件锁、回环对端进程识别与自重启常量。

pub mod error;
pub mod file_lock;
pub mod fs_atomic;
pub mod peer_pid;
pub mod process;
pub mod relaunch;

#[cfg(test)]
mod tests {
    use std::fs;
    use std::time::Duration;

    #[cfg(unix)]
    use crate::error::SysError;
    use crate::file_lock::FileLock;
    use crate::fs_atomic::write_atomic;
    use crate::process::{is_pid_alive, read_process_ancestors};
    use crate::relaunch::{resolve_startup_executable, EXIT_CODE_ROLLBACK_RESTART};

    #[test]
    fn current_process_is_alive_and_zero_is_dead() {
        let self_pid = std::process::id();
        assert!(is_pid_alive(self_pid));
        assert!(!is_pid_alive(0));
        let ancestors = read_process_ancestors(self_pid, 6);
        assert!(ancestors.first().copied() == Some(self_pid));
    }

    #[test]
    fn write_atomic_creates_and_overwrites_cleanly() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let target = dir.path().join("nested").join("marker.json");
        write_atomic(&target, br#"{"ok":true}"#)?;
        assert_eq!(fs::read_to_string(&target)?, r#"{"ok":true}"#);

        write_atomic(&target, br#"{"ok":false}"#)?;
        assert_eq!(fs::read_to_string(&target)?, r#"{"ok":false}"#);
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn write_atomic_preserves_symlink_and_detects_loop() -> Result<(), Box<dyn std::error::Error>> {
        use std::os::unix::fs::symlink;

        let dir = tempfile::tempdir()?;
        let real_file = dir.path().join("real.json");
        fs::write(&real_file, b"v1")?;
        let link_file = dir.path().join("link.json");
        symlink(&real_file, &link_file)?;

        write_atomic(&link_file, b"v2")?;
        assert!(fs::symlink_metadata(&link_file)?.file_type().is_symlink());
        assert_eq!(fs::read_to_string(&real_file)?, "v2");

        let loop_a = dir.path().join("loop_a");
        let loop_b = dir.path().join("loop_b");
        symlink(&loop_b, &loop_a)?;
        symlink(&loop_a, &loop_b)?;
        let res = write_atomic(&loop_a, b"boom");
        assert!(matches!(res, Err(SysError::SymlinkLoop(_))));
        Ok(())
    }

    #[test]
    fn cross_fd_file_lock_blocks_second_exclusive_acquire() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let lock_path = dir.path().join("config.lock");
        let guard1 = FileLock::acquire_exclusive(&lock_path, Duration::from_millis(100))?;
        assert_eq!(guard1.path(), lock_path.as_path());

        let second = FileLock::try_acquire_exclusive(&lock_path)?;
        assert!(second.is_none());

        drop(guard1);
        let third = FileLock::try_acquire_exclusive(&lock_path)?;
        assert!(third.is_some());
        Ok(())
    }

    #[test]
    fn relaunch_constants_and_executable_resolution() -> Result<(), Box<dyn std::error::Error>> {
        assert_eq!(EXIT_CODE_ROLLBACK_RESTART, 43);
        let exe = resolve_startup_executable()?;
        assert!(exe.exists());
        Ok(())
    }
}
