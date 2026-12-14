use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use crate::error::SysError;
use crate::fs_atomic::write_atomic_mode;

/// 自更新自动回滚完成退出码：通知桌面宿主（Flutter `desktop_monitor_io.dart`）或守护器立即快速重启还原后的旧版。
pub const EXIT_CODE_ROLLBACK_RESTART: i32 = 43;

/// 兼容早期 `Restart=on-failure` systemd 单元的非零重启触发退出码。
pub const EXIT_CODE_LEGACY_SYSTEMD_RESTART: i32 = 42;

pub const ENV_SUPERVISED: &str = "QINGYA_SUPERVISED";
pub const ENV_LEGACY_SUPERVISED: &str = "AGENT_STATUS_SUPERVISED";
pub const ENV_PID_FILE: &str = "QINGYA_PID_FILE";
pub const ENV_LEGACY_PID_FILE: &str = "AGENT_STATUS_PID_FILE";
pub const ENV_UPGRADE_READY_FILE: &str = "QINGYA_UPGRADE_READY_FILE";
pub const ENV_UPGRADE_VERIFY_TIMEOUT_SEC: &str = "QINGYA_UPGRADE_VERIFY_TIMEOUT_SEC";
pub const UPGRADE_STARTUP_MAX_BOOTS: u32 = 2;

fn is_truthy_env(key: &str) -> bool {
    std::env::var(key).is_ok_and(|val| {
        matches!(
            val.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        )
    })
}

/// 判断当前进程是否由外部守护进程（如 `systemd` 或桌面客户端）托管生命周期。
pub fn is_supervised() -> bool {
    if is_truthy_env(ENV_SUPERVISED) || is_truthy_env(ENV_LEGACY_SUPERVISED) {
        return true;
    }
    std::env::var("INVOCATION_ID").is_ok_and(|v| !v.trim().is_empty())
}

/// 判断是否在未显式标记 `QINGYA_SUPERVISED` 的旧版 `systemd` 单元下运行（需非零退出码 42 触发重启）。
pub fn needs_nonzero_exit_for_restart() -> bool {
    if is_truthy_env(ENV_SUPERVISED) || is_truthy_env(ENV_LEGACY_SUPERVISED) {
        return false;
    }
    std::env::var("INVOCATION_ID").is_ok_and(|v| !v.trim().is_empty())
}

/// 在进程启动初期解析并规范化当前可执行文件绝对路径，避免自更新将原文件移为 `.bak` 后路径失真。
pub fn resolve_startup_executable() -> Result<PathBuf, SysError> {
    let exe = std::env::current_exe().map_err(|err| SysError::Io {
        context: "current_exe",
        source: err,
    })?;
    Ok(fs::canonicalize(&exe).unwrap_or(exe))
}

/// 在无外部守护器的独立部署模式下，拉起与当前会话解耦的后台新版本进程并返回子进程 `PID`。
pub fn spawn_detached(
    exe_path: &Path,
    args: &[OsString],
    extra_env: &[(OsString, OsString)],
) -> Result<u32, SysError> {
    if exe_path.as_os_str().is_empty() {
        return Err(SysError::InvalidExecutablePath);
    }

    let mut cmd = Command::new(exe_path);
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());

    for (k, v) in extra_env {
        cmd.env(k, v);
    }

    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // 独立进程组脱离父进程信号传递，无需额外 unsafe pre_exec。
        cmd.process_group(0);
    }

    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        use windows_sys::Win32::System::Threading::{
            CREATE_NEW_PROCESS_GROUP, CREATE_NO_WINDOW, DETACHED_PROCESS,
        };
        cmd.creation_flags(CREATE_NEW_PROCESS_GROUP | DETACHED_PROCESS | CREATE_NO_WINDOW);
    }

    let child = cmd.spawn().map_err(|err| SysError::Io {
        context: "spawn_detached",
        source: err,
    })?;
    let pid = child.id();

    let pid_file = std::env::var_os(ENV_PID_FILE)
        .or_else(|| std::env::var_os(ENV_LEGACY_PID_FILE))
        .map(PathBuf::from);
    if let Some(path) = pid_file.filter(|p| !p.as_os_str().is_empty()) {
        let content = format!("{pid}\n");
        if let Err(_err) = write_atomic_mode(&path, content.as_bytes(), 0o644) {
            // PID 文件仅作辅助记录，写入失败不中断已拉起的新进程
        }
    }

    Ok(pid)
}
