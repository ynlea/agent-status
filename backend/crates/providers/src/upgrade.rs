//! 采集端自更新事务校验、原子备份回滚与防崩溃循环退出码 `43` 守卫（`ManagedUpgradeGuard`）。

use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

use core_types::common::{now_timestamp_ms, TimestampMs};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use sys::fs_atomic::write_atomic_mode;
use sys::relaunch::{
    ENV_UPGRADE_VERIFY_TIMEOUT_SEC, EXIT_CODE_ROLLBACK_RESTART, UPGRADE_STARTUP_MAX_BOOTS,
};
use url::Url;

use crate::ProviderError;

const LEGACY_ENV_UPGRADE_VERIFY_TIMEOUT_SEC: &str = "AGENT_STATUS_UPGRADE_VERIFY_TIMEOUT_SEC";
pub const MAX_SELF_UPDATE_BYTES: u64 = 128 * 1024 * 1024;
const DEFAULT_GH_PROXIES: [&str; 2] = ["https://ghfast.top/", "https://gh-proxy.com/"];

/// 判断字符串是否为合法 64 位小写或大写十六进制 SHA-256 摘要。
pub fn is_valid_sha256_hex(raw: &str) -> bool {
    let s = raw.trim();
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// 流式计算指定文件的 SHA-256 十六进制摘要（小写）。
pub fn sha256_file_hex(path: &Path) -> Option<String> {
    let mut file = fs::File::open(path).ok()?;
    let mut hasher = Sha256::new();
    let mut buf = [0_u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        if let Some(slice) = buf.get(..n) {
            hasher.update(slice);
        }
    }
    Some(hex::encode(hasher.finalize()))
}

/// 将 `std::env::consts::ARCH` 映射为发布产物使用的统一架构名称。
pub fn release_arch_name() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" => "amd64",
        "aarch64" => "arm64",
        other => other,
    }
}

/// 解析自更新下载地址：支持缺省（自动拼接服务端 `/api/v2/releases/download`）、服务端相对路径 `/api/...` 与外部 `https://` 地址。
pub fn resolve_self_update_url(
    server_url: &str,
    target_version: Option<&str>,
    download_url: Option<&str>,
) -> Result<(String, DownloadUrlKind), ProviderError> {
    let base = server_url.trim().trim_end_matches('/');
    let raw_dl = download_url.map(str::trim).unwrap_or("");
    let full_url = if raw_dl.is_empty() {
        if base.is_empty() {
            return Err(ProviderError::Config(String::from(
                "server_url 未配置且缺少 download_url",
            )));
        }
        let ver = target_version
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("latest");
        let os = std::env::consts::OS;
        let arch = release_arch_name();
        let mut parsed_base = Url::parse(base)
            .map_err(|err| ProviderError::Config(format!("无效的 server_url: {err}")))?;
        let base_path = parsed_base.path().trim_end_matches('/').to_owned();
        parsed_base.set_path(&format!("{base_path}/api/v2/releases/download"));
        parsed_base
            .query_pairs_mut()
            .append_pair("version", ver)
            .append_pair("os", os)
            .append_pair("arch", arch)
            .append_pair("proxy", "1");
        parsed_base.to_string()
    } else if raw_dl.starts_with("//") {
        return Err(ProviderError::Config(String::from(
            "download_url 不允许使用 protocol-relative 地址",
        )));
    } else if raw_dl.starts_with('/') {
        if base.is_empty() {
            return Err(ProviderError::Config(String::from(
                "server_url 未配置，无法解析相对 download_url",
            )));
        }
        format!("{base}{raw_dl}")
    } else {
        raw_dl.to_owned()
    };

    let kind = validate_upgrade_download_url(base, &full_url)?;
    Ok((full_url, kind))
}

/// 为外部 GitHub Releases 资产构建直连 + 公共加速源候选列表。
pub fn build_external_download_candidates(target_url: &str) -> Vec<(String, String)> {
    let is_github = target_url.starts_with("https://github.com/");
    let first_label = if is_github {
        String::from("GitHub 直连")
    } else {
        String::from("外部直连")
    };
    let mut out = vec![(first_label, target_url.to_owned())];
    if !is_github {
        return out;
    }

    let raw_list: Vec<String> = if let Ok(env_val) = std::env::var("QINGYA_GH_PROXY")
        .or_else(|_| std::env::var("AGENT_STATUS_GH_PROXY"))
    {
        let trimmed = env_val.trim();
        if matches!(
            trimmed.to_ascii_lowercase().as_str(),
            "" | "off" | "none" | "direct" | "0" | "false"
        ) {
            return out;
        }
        trimmed.split(',').map(|s| s.trim().to_owned()).collect()
    } else {
        DEFAULT_GH_PROXIES
            .iter()
            .map(|s| (*s).to_owned())
            .collect()
    };

    let mut seen = std::collections::HashSet::new();
    for item in raw_list {
        let mut px = item.trim().to_owned();
        if px.is_empty() {
            continue;
        }
        let Ok(u) = Url::parse(&px) else {
            continue;
        };
        if !u.scheme().eq_ignore_ascii_case("https")
            || !u.username().is_empty()
            || u.password().is_some()
        {
            continue;
        }
        if !px.ends_with('/') {
            px.push('/');
        }
        if !seen.insert(px.clone()) {
            continue;
        }
        let label = u
            .host_str()
            .map(str::to_owned)
            .unwrap_or_else(|| String::from("加速源"));
        out.push((label, format!("{px}{target_url}")));
    }
    out
}

/// 将已通过自检的暂存二进制 `new_path` 原子替换至 `exe_path`，原文件保留为 `.bak` 并在激活失败时自动回滚。
pub fn replace_binary_with_rollback(exe_path: &Path, new_path: &Path) -> Result<(), ProviderError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(new_path, fs::Permissions::from_mode(0o755)).map_err(|source| {
            ProviderError::Io {
                path: new_path.to_path_buf(),
                source,
            }
        })?;
    }

    let bak_path = PathBuf::from(format!("{}.bak", exe_path.display()));
    if bak_path.exists() {
        if let Err(_err) = fs::remove_file(&bak_path) {
            // 旧备份清理失败继续尝试覆盖重命名
        }
    }

    let had_old = exe_path.exists();
    if had_old {
        fs::rename(exe_path, &bak_path).map_err(|source| ProviderError::Io {
            path: exe_path.to_path_buf(),
            source,
        })?;
    }
    if let Err(source) = fs::rename(new_path, exe_path) {
        if had_old {
            if let Err(_restore_err) = fs::rename(&bak_path, exe_path) {}
        }
        return Err(ProviderError::Io {
            path: new_path.to_path_buf(),
            source,
        });
    }
    Ok(())
}

/// 位于 `<exe>.upgrade.json` 的自更新事务状态标记。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpgradeMarker {
    pub command_id: String,
    pub machine_id: String,
    pub from_version: String,
    pub to_version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to_sha256: Option<String>,
    pub backup_path: String,
    pub started_at_ms: TimestampMs,
    #[serde(default)]
    pub boot_count: u32,
    #[serde(default)]
    pub rolled_back: bool,
    #[serde(default)]
    pub rollback_failed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rollback_err: Option<String>,
}

/// 下载源安全分类结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DownloadUrlKind {
    /// 与配置的 `server_url` 同源且位于 `/api/v2/releases/download` 或 `/api/v1/releases/download`。
    TrustedServer,
    /// 外部 `https://` 资产地址（严禁携带 `Authorization` 请求头，且必须显式校验 64 位 SHA-256）。
    ExternalHttps,
}

/// 校验自更新下载链接的同源信任边界与协议安全性。
pub fn validate_upgrade_download_url(
    server_url: &str,
    download_url: &str,
) -> Result<DownloadUrlKind, ProviderError> {
    let raw = download_url.trim();
    if raw.is_empty() {
        return Err(ProviderError::Config(String::from("download_url 不能为空")));
    }
    // 在 Url::parse 归一化之前拦截原始路径中的 `..` / `%2e` / 反斜杠穿越序列。
    let raw_without_scheme = raw
        .split_once("://")
        .map_or(raw, |(_, rest)| rest);
    let raw_path = raw_without_scheme
        .split_once('/')
        .map_or("", |(_, tail)| {
            let no_frag = tail.split_once('#').map_or(tail, |(p, _)| p);
            no_frag.split_once('?').map_or(no_frag, |(p, _)| p)
        });
    let raw_path_lower = raw_path.to_ascii_lowercase();
    if raw_path_lower.split('/').any(|seg| seg == "..")
        || raw_path_lower.contains("..")
        || raw_path_lower.contains("%2e")
        || raw_path_lower.contains('\\')
    {
        return Err(ProviderError::Config(String::from(
            "download_url 包含非法路径穿越字符",
        )));
    }
    let parsed = Url::parse(raw)
        .map_err(|err| ProviderError::Config(format!("无效的 download_url: {err}")))?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(ProviderError::Config(String::from(
            "download_url 禁止包含 userinfo 凭据",
        )));
    }
    let path_lower = parsed.path().to_ascii_lowercase();
    if path_lower.contains("..")
        || path_lower.contains("%2e")
        || path_lower.starts_with("//")
    {
        return Err(ProviderError::Config(String::from(
            "download_url 包含非法路径穿越字符",
        )));
    }

    if let Ok(srv) = Url::parse(server_url.trim()) {
        let same_origin = parsed.scheme().eq_ignore_ascii_case(srv.scheme())
            && parsed
                .host_str()
                .zip(srv.host_str())
                .is_some_and(|(a, b)| a.eq_ignore_ascii_case(b))
            && parsed.port_or_known_default() == srv.port_or_known_default();
        if same_origin {
            let base_path = srv.path().trim_end_matches('/');
            let v2_prefix = format!("{base_path}/api/v2/releases/download");
            let v1_prefix = format!("{base_path}/api/v1/releases/download");
            if parsed.path().starts_with(&v2_prefix) || parsed.path().starts_with(&v1_prefix) {
                return Ok(DownloadUrlKind::TrustedServer);
            }
        }
    }

    if !parsed.scheme().eq_ignore_ascii_case("https") {
        return Err(ProviderError::Config(String::from(
            "非受信任外部下载地址必须使用 https://",
        )));
    }
    Ok(DownloadUrlKind::ExternalHttps)
}

pub fn upgrade_marker_path(exe_path: &Path) -> PathBuf {
    PathBuf::from(format!("{}.upgrade.json", exe_path.display()))
}

pub fn upgrade_verify_timeout() -> Duration {
    for key in [
        ENV_UPGRADE_VERIFY_TIMEOUT_SEC,
        LEGACY_ENV_UPGRADE_VERIFY_TIMEOUT_SEC,
    ] {
        if let Ok(raw) = std::env::var(key) {
            if let Ok(sec) = raw.trim().parse::<u64>() {
                if sec > 0 {
                    return Duration::from_secs(sec);
                }
            }
        }
    }
    Duration::from_secs(30)
}

pub fn load_upgrade_marker(exe_path: &Path) -> Result<Option<UpgradeMarker>, ProviderError> {
    let p = upgrade_marker_path(exe_path);
    match fs::read(&p) {
        Ok(raw) => Ok(Some(serde_json::from_slice(&raw)?)),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(source) => Err(ProviderError::Io { path: p, source }),
    }
}

pub fn save_upgrade_marker(exe_path: &Path, marker: &UpgradeMarker) -> Result<(), ProviderError> {
    let p = upgrade_marker_path(exe_path);
    let mut encoded = serde_json::to_vec_pretty(marker)?;
    encoded.push(b'\n');
    write_atomic_mode(&p, &encoded, 0o600)?;
    Ok(())
}

pub fn remove_upgrade_marker(exe_path: &Path) {
    let p = upgrade_marker_path(exe_path);
    if let Err(_err) = fs::remove_file(&p) {
        // 标记文件已清理或不存在时忽略
    }
    let tmp = PathBuf::from(format!("{}.tmp", p.display()));
    if let Err(_err) = fs::remove_file(&tmp) {
        // 临时文件不存在时忽略
    }
}

/// 将 `<exe>.bak` 原子回滚覆盖回 `<exe>`（保留 `.broken` 以便恢复失败时回退现场）。
pub fn restore_backup_binary(exe_path: &Path, bak_path: &Path) -> Result<(), ProviderError> {
    if exe_path.as_os_str().is_empty() {
        return Err(ProviderError::Config(String::from("可执行文件路径为空")));
    }
    let effective_bak = if bak_path.as_os_str().is_empty() {
        PathBuf::from(format!("{}.bak", exe_path.display()))
    } else {
        bak_path.to_path_buf()
    };
    if !effective_bak.is_file() {
        return Err(ProviderError::Config(format!(
            "备份二进制不存在: {}",
            effective_bak.display()
        )));
    }

    let broken = PathBuf::from(format!("{}.broken", exe_path.display()));
    if broken.exists() {
        if let Err(_err) = fs::remove_file(&broken) {
            // 忽略残留 broken 文件清理失败
        }
    }
    if exe_path.exists() {
        fs::rename(exe_path, &broken).map_err(|source| ProviderError::Io {
            path: exe_path.to_path_buf(),
            source,
        })?;
    }
    if let Err(source) = fs::rename(&effective_bak, exe_path) {
        // 尽力恢复原位，避免两边都没有可执行文件。
        if let Err(_restore_err) = fs::rename(&broken, exe_path) {}
        return Err(ProviderError::Io {
            path: effective_bak,
            source,
        });
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(_err) = fs::set_permissions(exe_path, fs::Permissions::from_mode(0o755)) {}
    }
    if let Err(_err) = fs::remove_file(&broken) {}
    Ok(())
}

/// 立即清理标记并后台有限次重试移除 `.bak` / `.broken` / `.new`（兼容 Windows 旧进程句柄延迟释放）。
pub fn cleanup_upgrade_artifacts_async(exe_path: PathBuf) {
    if exe_path.as_os_str().is_empty() {
        return;
    }
    remove_upgrade_marker(&exe_path);
    let mut remaining: Vec<PathBuf> = [
        format!("{}.bak", exe_path.display()),
        format!("{}.broken", exe_path.display()),
        format!("{}.new", exe_path.display()),
    ]
    .into_iter()
    .map(PathBuf::from)
    .filter(|p| {
        if !p.exists() {
            return false;
        }
        fs::remove_file(p).is_err()
    })
    .collect();

    if remaining.is_empty() {
        return;
    }
    tokio::spawn(async move {
        let mut ticker = tokio::time::interval(Duration::from_millis(500));
        for _ in 0..30 {
            ticker.tick().await;
            remaining.retain(|p| p.exists() && fs::remove_file(p).is_err());
            if remaining.is_empty() {
                break;
            }
        }
    });
}

/// `ManagedUpgradeGuard` 在启动检查、自更新完成或健康观察超时后给出的明确处置指令。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UpgradeGuardDecision {
    /// 无需特殊回滚，继续正常启动运行。
    Continue,
    /// 自更新已完成落盘替换并安排重启，应以指定退出码退出（托管模式 0/42，独立模式已拉起新进程后 0）。
    ExitSelfUpdateRestart(i32),
    /// 已将旧版二进制原子还原，应立即以退出码 `43` 退出通知守护进程快速拉起旧版。
    ExitRollbackRestart(i32),
    /// 回滚尝试失败：严禁退出码 43 避免死循环，保持当前进程运行并上报失败状态。
    RollbackFailedKeepRunning(String),
}

/// 协调新版本启动计数、观察期超时自动回滚与首次健康上报清理的单锁守卫。
pub struct ManagedUpgradeGuard {
    exe_path: PathBuf,
    enabled: bool,
    inner: Mutex<Option<UpgradeMarker>>,
}

impl ManagedUpgradeGuard {
    /// 初始化升级守卫；`local` 桌面内嵌模式与一次性诊断命令必须传入 `enabled = false`。
    pub fn new(exe_path: PathBuf, enabled: bool) -> Self {
        Self {
            exe_path,
            enabled,
            inner: Mutex::new(None),
        }
    }

    /// 进程启动初期调用：读取并递增 `boot_count`，超过最大允许启动次数（2）时自动触发回滚。
    pub fn on_startup(&self) -> UpgradeGuardDecision {
        if !self.enabled || self.exe_path.as_os_str().is_empty() {
            return UpgradeGuardDecision::Continue;
        }
        let Ok(Some(mut marker)) = load_upgrade_marker(&self.exe_path) else {
            return UpgradeGuardDecision::Continue;
        };

        // 已触发过回滚或回滚失败时不再二次触发 exit 43，留待首次健康上报后回报状态并清理标记。
        if marker.rolled_back || marker.rollback_failed {
            if let Ok(mut guard) = self.inner.lock() {
                *guard = Some(marker);
            }
            return UpgradeGuardDecision::Continue;
        }

        marker.boot_count = marker.boot_count.saturating_add(1);
        if marker.started_at_ms <= 0 {
            marker.started_at_ms = now_timestamp_ms();
        }
        if let Err(_err) = save_upgrade_marker(&self.exe_path, &marker) {}

        if marker.boot_count > UPGRADE_STARTUP_MAX_BOOTS {
            return self.perform_rollback_locked(
                marker,
                "新版本连续未能完成首次健康上报，已超过最大重启尝试次数",
            );
        }

        if let Ok(mut guard) = self.inner.lock() {
            *guard = Some(marker);
        }
        UpgradeGuardDecision::Continue
    }

    /// 配置加载失败或健康观察超时时调用，尝试原子还原旧版二进制。
    pub fn trigger_rollback(&self, reason: &str) -> UpgradeGuardDecision {
        if !self.enabled {
            return UpgradeGuardDecision::Continue;
        }
        let marker_opt = self
            .inner
            .lock()
            .ok()
            .and_then(|mut g| g.take())
            .or_else(|| load_upgrade_marker(&self.exe_path).ok().flatten());
        let Some(marker) = marker_opt else {
            return UpgradeGuardDecision::Continue;
        };
        if marker.rolled_back || marker.rollback_failed {
            return UpgradeGuardDecision::Continue;
        }
        self.perform_rollback_locked(marker, reason)
    }

    /// 预览当前持有的升级/回滚标记（不提前删除磁盘文件，供先补报结果再清理）。
    pub fn peek_pending_marker(&self) -> Option<UpgradeMarker> {
        if !self.enabled {
            return None;
        }
        self.inner.lock().ok().and_then(|g| g.clone())
    }

    /// 首次健康心跳上报与可选回滚补报全部完成后调用：移除内存与磁盘标记并异步清理 `.bak`/`.new`/`.broken`。
    pub fn finalize_first_healthy_report(&self) {
        if !self.enabled {
            return;
        }
        if let Ok(mut g) = self.inner.lock() {
            let _ = g.take();
        }
        cleanup_upgrade_artifacts_async(self.exe_path.clone());
    }

    /// 首次健康心跳上报成功后调用：返回待补报的回滚标记（若有）并清理全部升级产物。
    pub fn on_first_healthy_report(&self) -> Option<UpgradeMarker> {
        if !self.enabled {
            return None;
        }
        let marker = self.inner.lock().ok().and_then(|mut g| g.take())?;
        cleanup_upgrade_artifacts_async(self.exe_path.clone());
        Some(marker)
    }

    fn perform_rollback_locked(
        &self,
        mut marker: UpgradeMarker,
        reason: &str,
    ) -> UpgradeGuardDecision {
        let bak = PathBuf::from(&marker.backup_path);
        match restore_backup_binary(&self.exe_path, &bak) {
            Ok(()) => {
                marker.rolled_back = true;
                marker.rollback_err = Some(reason.to_owned());
                if let Err(_err) = save_upgrade_marker(&self.exe_path, &marker) {}
                UpgradeGuardDecision::ExitRollbackRestart(EXIT_CODE_ROLLBACK_RESTART)
            }
            Err(err) => {
                // 反崩溃循环红线：备份恢复失败时绝不以 43 退出，防止宿主守护进程无限拉起。
                let msg = format!("{reason}; 恢复备份失败: {err}");
                marker.rollback_failed = true;
                marker.rollback_err = Some(msg.clone());
                if let Err(_save_err) = save_upgrade_marker(&self.exe_path, &marker) {}
                if let Ok(mut guard) = self.inner.lock() {
                    *guard = Some(marker);
                }
                UpgradeGuardDecision::RollbackFailedKeepRunning(msg)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use sys::relaunch::EXIT_CODE_ROLLBACK_RESTART;

    use super::{
        is_valid_sha256_hex, load_upgrade_marker, replace_binary_with_rollback,
        resolve_self_update_url, save_upgrade_marker, sha256_file_hex,
        validate_upgrade_download_url, DownloadUrlKind, ManagedUpgradeGuard, UpgradeGuardDecision,
        UpgradeMarker,
    };

    #[test]
    fn upgrade_url_validation_and_exit_43_anti_crash_loop_guard(
    ) -> Result<(), Box<dyn std::error::Error>> {
        assert_eq!(
            validate_upgrade_download_url(
                "https://status.example.com",
                "https://status.example.com/api/v2/releases/download/qingya-linux-amd64"
            )?,
            DownloadUrlKind::TrustedServer
        );
        assert_eq!(
            validate_upgrade_download_url(
                "https://status.example.com",
                "https://github.com/org/repo/releases/download/v2.0.0/qingya"
            )?,
            DownloadUrlKind::ExternalHttps
        );
        assert!(validate_upgrade_download_url(
            "https://status.example.com",
            "http://evil.example.com/qingya"
        )
        .is_err());
        assert!(validate_upgrade_download_url(
            "https://status.example.com",
            "https://status.example.com/api/v2/releases/download/../../etc/passwd"
        )
        .is_err());

        let dir = tempfile::tempdir()?;
        let exe = dir.path().join("qingya");
        let bak = dir.path().join("qingya.bak");
        fs::write(&exe, b"broken-v2")?;
        fs::write(&bak, b"good-v1")?;

        save_upgrade_marker(
            &exe,
            &UpgradeMarker {
                command_id: String::from("cmd-1"),
                machine_id: String::from("m1"),
                from_version: String::from("1.0.0"),
                to_version: String::from("2.0.0"),
                from_sha256: None,
                to_sha256: None,
                backup_path: bak.display().to_string(),
                started_at_ms: 1_765_700_000_000,
                boot_count: 2,
                rolled_back: false,
                rollback_failed: false,
                rollback_err: None,
            },
        )?;

        // 第 3 次启动超过上限 2：还原旧版并返回退出码 43。
        let guard = ManagedUpgradeGuard::new(exe.clone(), true);
        let decision = guard.on_startup();
        assert_eq!(
            decision,
            UpgradeGuardDecision::ExitRollbackRestart(EXIT_CODE_ROLLBACK_RESTART)
        );
        assert_eq!(fs::read(&exe)?, b"good-v1");
        let saved = load_upgrade_marker(&exe)?.ok_or("missing marker")?;
        assert!(saved.rolled_back);

        // 回滚后再次启动绝不再触发 43 循环。
        let guard_after = ManagedUpgradeGuard::new(exe.clone(), true);
        assert_eq!(guard_after.on_startup(), UpgradeGuardDecision::Continue);
        Ok(())
    }

    #[test]
    fn self_update_url_resolution_atomic_swap_and_peek_finalize(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let (default_url, default_kind) =
            resolve_self_update_url("https://status.example.com/sub", Some("v2.1.0"), None)?;
        assert_eq!(default_kind, DownloadUrlKind::TrustedServer);
        assert!(default_url.starts_with("https://status.example.com/sub/api/v2/releases/download?"));
        assert!(default_url.contains("version=v2.1.0"));
        assert!(default_url.contains("proxy=1"));

        let (rel_url, rel_kind) = resolve_self_update_url(
            "https://status.example.com",
            None,
            Some("/api/v2/releases/download?version=v2.1.0&os=linux&arch=amd64"),
        )?;
        assert_eq!(rel_kind, DownloadUrlKind::TrustedServer);
        assert_eq!(
            rel_url,
            "https://status.example.com/api/v2/releases/download?version=v2.1.0&os=linux&arch=amd64"
        );
        assert!(resolve_self_update_url(
            "https://status.example.com",
            None,
            Some("//evil.example.com/qingya")
        )
        .is_err());

        let dir = tempfile::tempdir()?;
        let exe = dir.path().join("qingya");
        let staged = dir.path().join("qingya.new");
        let bak = dir.path().join("qingya.bak");
        fs::write(&exe, b"old-bin-v1")?;
        fs::write(&staged, b"new-bin-v2")?;
        replace_binary_with_rollback(&exe, &staged)?;
        assert_eq!(fs::read(&exe)?, b"new-bin-v2");
        assert_eq!(fs::read(&bak)?, b"old-bin-v1");
        let sha = sha256_file_hex(&exe).ok_or("missing sha256")?;
        assert!(is_valid_sha256_hex(&sha));

        save_upgrade_marker(
            &exe,
            &UpgradeMarker {
                command_id: String::from("cmd-rb"),
                machine_id: String::from("m1"),
                from_version: String::from("2.0.0"),
                to_version: String::from("2.1.0"),
                from_sha256: None,
                to_sha256: Some(sha),
                backup_path: bak.display().to_string(),
                started_at_ms: 1_765_700_000_000,
                boot_count: 1,
                rolled_back: true,
                rollback_failed: false,
                rollback_err: None,
            },
        )?;
        let guard = ManagedUpgradeGuard::new(exe.clone(), true);
        assert_eq!(guard.on_startup(), UpgradeGuardDecision::Continue);
        // peek 在上报完成前保留标记，finalize 后清理。
        let peeked = guard.peek_pending_marker().ok_or("expected peeked marker")?;
        assert!(peeked.rolled_back);
        assert_eq!(peeked.command_id, "cmd-rb");
        assert!(load_upgrade_marker(&exe)?.is_some());
        guard.finalize_first_healthy_report();
        assert!(guard.peek_pending_marker().is_none());
        assert!(load_upgrade_marker(&exe)?.is_none());
        Ok(())
    }
}
