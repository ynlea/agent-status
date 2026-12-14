//! Orca 多账号目录槽位发现、软链接规范化去重与 Windows WSL 跨子系统 UNC 路径发现（5 分钟缓存）。

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use foldhash::{HashSet, HashSetExt};

const WSL_CACHE_TTL: Duration = Duration::from_secs(300);

struct WslCacheEntry {
    captured_at: Instant,
    homes: Vec<PathBuf>,
}

static WSL_HOME_CACHE: OnceLock<Mutex<Option<WslCacheEntry>>> = OnceLock::new();

/// 获取当前宿主操作系统的规范名称（`linux` / `windows` / `darwin`）。
pub const fn current_goos() -> &'static str {
    if cfg!(target_os = "windows") {
        "windows"
    } else if cfg!(target_os = "macos") {
        "darwin"
    } else {
        "linux"
    }
}

/// 获取当前用户主目录。
pub fn user_home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

/// 展开 `~`、`~/...` 与 `~\...` 前缀路径。
pub fn expand_home_path(raw: &str, home: Option<&Path>) -> PathBuf {
    let trimmed = raw.trim();
    if trimmed == "~" {
        if let Some(h) = home {
            return h.to_path_buf();
        }
    } else if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        if let Some(h) = home {
            return h.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

/// 解析软链接生成规范目录去重键，防止 Orca 配置软链接回指默认主目录导致双倍重复扫描。
pub fn canonical_dir_key(path: &Path, is_windows: bool) -> String {
    let resolved = fs::canonicalize(path).unwrap_or_else(|_| normalize_lexical_path(path));
    let text = resolved.to_string_lossy();
    if is_windows {
        text.to_ascii_lowercase()
    } else {
        text.into_owned()
    }
}

fn normalize_lexical_path(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        out.push(comp.as_os_str());
    }
    out
}

/// 按规范化目录键保序去重路径列表。
pub fn dedupe_paths(paths: impl IntoIterator<Item = PathBuf>, is_windows: bool) -> Vec<PathBuf> {
    let mut seen = HashSet::with_capacity(16);
    let mut out = Vec::new();
    for p in paths {
        if p.as_os_str().is_empty() {
            continue;
        }
        let key = canonical_dir_key(&p, is_windows);
        if seen.insert(key) {
            out.push(p);
        }
    }
    out
}

/// 返回候选 Orca `userData` 根目录列表（严格对齐 `orcaUserDataDirs` 优先级，包含 WSL `.local/share/orca`）。
pub fn orca_user_data_dirs(
    goos: &str,
    home: Option<&Path>,
    app_data: Option<&str>,
    xdg_config_home: Option<&str>,
    orca_user_data_env: Option<&str>,
) -> Vec<PathBuf> {
    let is_win = goos.eq_ignore_ascii_case("windows");
    let mut candidates = Vec::with_capacity(8);

    if let Some(explicit) = orca_user_data_env.map(str::trim).filter(|s| !s.is_empty()) {
        candidates.push(PathBuf::from(explicit));
    }

    if let Some(h) = home.filter(|p| !p.as_os_str().is_empty()) {
        if is_win {
            if let Some(ad) = app_data.map(str::trim).filter(|s| !s.is_empty()) {
                candidates.push(PathBuf::from(ad).join("orca"));
            } else {
                candidates.push(h.join("AppData").join("Roaming").join("orca"));
            }
        } else if goos.eq_ignore_ascii_case("darwin") {
            candidates.push(h.join("Library").join("Application Support").join("orca"));
        } else {
            if let Some(xdg) = xdg_config_home.map(str::trim).filter(|s| !s.is_empty()) {
                let xdg_path = PathBuf::from(xdg);
                candidates.push(xdg_path.join("orca"));
                candidates.push(xdg_path.join("Orca"));
            }
            candidates.push(h.join(".config").join("orca"));
            candidates.push(h.join(".config").join("Orca"));
            candidates.push(h.join(".orca"));
            candidates.push(h.join(".local").join("share").join("orca"));
        }
    }

    dedupe_paths(candidates, is_win)
}

fn non_hidden_child_dirs(parent: &Path) -> Vec<PathBuf> {
    let Ok(entries) = fs::read_dir(parent) else {
        return Vec::new();
    };
    let mut dirs = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.is_empty() || name_str.starts_with('.') {
            continue;
        }
        let child_path = entry.path();
        // 使用 fs::metadata 跟随软链接判断目标是否为真实目录。
        if fs::metadata(&child_path).is_ok_and(|m| m.is_dir()) {
            dirs.push(child_path);
        }
    }
    dirs.sort();
    dirs
}

/// 发现 Orca 托管的 Claude 多账号项目目录，并排除软链接回指 `existing_roots` 的重复目录。
pub fn orca_claude_project_roots(
    goos: &str,
    home: Option<&Path>,
    app_data: Option<&str>,
    xdg_config_home: Option<&str>,
    orca_user_data_env: Option<&str>,
    existing_roots: &[PathBuf],
) -> Vec<PathBuf> {
    let is_win = goos.eq_ignore_ascii_case("windows");
    let mut seen = HashSet::with_capacity(existing_roots.len() + 8);
    for root in existing_roots {
        seen.insert(canonical_dir_key(root, is_win));
    }

    let mut out = Vec::new();
    for orca_dir in orca_user_data_dirs(goos, home, app_data, xdg_config_home, orca_user_data_env) {
        for slot in non_hidden_child_dirs(&orca_dir.join("claude-profiles")) {
            for candidate in [slot.join("home").join("projects"), slot.join("projects")] {
                if fs::metadata(&candidate).is_ok_and(|m| m.is_dir())
                    && seen.insert(canonical_dir_key(&candidate, is_win))
                {
                    out.push(candidate);
                }
            }
        }
        for slot in non_hidden_child_dirs(&orca_dir.join("claude-accounts")) {
            for candidate in [
                slot.join("auth").join("projects"),
                slot.join("home").join("projects"),
                slot.join("projects"),
            ] {
                if fs::metadata(&candidate).is_ok_and(|m| m.is_dir())
                    && seen.insert(canonical_dir_key(&candidate, is_win))
                {
                    out.push(candidate);
                }
            }
        }
    }
    out
}

/// 发现 Orca 托管的 Codex 多账号会话目录，并按软链接规范路径去重。
pub fn orca_codex_session_roots(
    goos: &str,
    home: Option<&Path>,
    app_data: Option<&str>,
    xdg_config_home: Option<&str>,
    orca_user_data_env: Option<&str>,
    existing_roots: &[PathBuf],
) -> Vec<PathBuf> {
    let is_win = goos.eq_ignore_ascii_case("windows");
    let mut seen = HashSet::with_capacity(existing_roots.len() + 8);
    for root in existing_roots {
        seen.insert(canonical_dir_key(root, is_win));
    }

    let mut out = Vec::new();
    for orca_dir in orca_user_data_dirs(goos, home, app_data, xdg_config_home, orca_user_data_env) {
        for slot in non_hidden_child_dirs(&orca_dir.join("codex-accounts")) {
            let candidate = slot.join("home").join("sessions");
            if fs::metadata(&candidate).is_ok_and(|m| m.is_dir())
                && seen.insert(canonical_dir_key(&candidate, is_win))
            {
                out.push(candidate);
            }
        }
        for candidate in [
            orca_dir
                .join("codex-runtime-home")
                .join("home")
                .join("sessions"),
            orca_dir
                .join("codex-runtime-home")
                .join("active")
                .join("host")
                .join("home")
                .join("sessions"),
        ] {
            if fs::metadata(&candidate).is_ok_and(|m| m.is_dir())
                && seen.insert(canonical_dir_key(&candidate, is_win))
            {
                out.push(candidate);
            }
        }
    }
    out
}

/// 判断目录是否为有效的 OpenCode 存储目录（包含 `opencode*.db` 文件或 `storage` 子目录）。
pub fn is_opencode_store_dir(dir: &Path) -> bool {
    let Ok(entries) = fs::read_dir(dir) else {
        return false;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        let lower = name_str.to_ascii_lowercase();
        let entry_path = entry.path();
        if lower == "storage" && fs::metadata(&entry_path).is_ok_and(|m| m.is_dir()) {
            return true;
        }
        if lower.starts_with("opencode")
            && lower.ends_with(".db")
            && fs::metadata(&entry_path).is_ok_and(|m| m.is_file())
        {
            return true;
        }
    }
    false
}

/// 发现 Orca 托管的 OpenCode 多账号数据目录。
pub fn orca_opencode_data_roots(
    goos: &str,
    home: Option<&Path>,
    app_data: Option<&str>,
    xdg_config_home: Option<&str>,
    orca_user_data_env: Option<&str>,
    existing_roots: &[PathBuf],
) -> Vec<PathBuf> {
    let is_win = goos.eq_ignore_ascii_case("windows");
    let mut seen = HashSet::with_capacity(existing_roots.len() + 8);
    for root in existing_roots {
        seen.insert(canonical_dir_key(root, is_win));
    }

    let mut out = Vec::new();
    for orca_dir in orca_user_data_dirs(goos, home, app_data, xdg_config_home, orca_user_data_env) {
        for slot in
            non_hidden_child_dirs(&orca_dir.join("managed-data-accounts").join("opencode"))
        {
            for candidate in [slot.join("data").join("opencode"), slot.join("opencode")] {
                if is_opencode_store_dir(&candidate)
                    && seen.insert(canonical_dir_key(&candidate, is_win))
                {
                    out.push(candidate);
                }
            }
        }
    }
    out
}

/// 判断目录是否为有效的 Antigravity 会话存储根目录（含 `brain/` 子目录或 `conversation_summaries.db`）。
pub fn is_antigravity_store_dir(dir: &Path) -> bool {
    fs::metadata(dir.join("brain")).is_ok_and(|m| m.is_dir())
        || fs::metadata(dir.join("conversation_summaries.db")).is_ok_and(|m| m.is_file())
}

/// 枚举容器目录（如 `agy-sessions`）下的有效 Antigravity 槽位子目录。
pub fn discover_antigravity_slot_dirs(container: &Path) -> Vec<PathBuf> {
    non_hidden_child_dirs(container)
        .into_iter()
        .filter(|dir| is_antigravity_store_dir(dir))
        .collect()
}

/// 发现本机或 WSL 环境下全部 Antigravity 会话根目录（标准目录 + Orca `agy-sessions` 槽位 + 跨盘符 `sessions`）。
pub fn default_antigravity_roots(
    goos: &str,
    home: Option<&Path>,
    gemini_cli_home: Option<&str>,
    app_data: Option<&str>,
    xdg_config_home: Option<&str>,
    orca_user_data_env: Option<&str>,
) -> Vec<PathBuf> {
    let is_win = goos.eq_ignore_ascii_case("windows");
    let mut out = Vec::with_capacity(12);

    let gemini_base = gemini_cli_home
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .or_else(|| home.map(|h| h.join(".gemini")));

    if let Some(base) = gemini_base.as_ref() {
        for sub in [
            "antigravity-cli",
            "antigravity",
            "antigravity-ide",
            "antigravity-insiders",
        ] {
            out.push(base.join(sub));
        }
    }

    for orca_dir in orca_user_data_dirs(goos, home, app_data, xdg_config_home, orca_user_data_env) {
        out.extend(discover_antigravity_slot_dirs(&orca_dir.join("agy-sessions")));
        for acp in [
            orca_dir
                .join("antigravity-agy-chat")
                .join("antigravity-acp"),
            orca_dir.join("antigravity-chat").join("antigravity-acp"),
        ] {
            if is_antigravity_store_dir(&acp) {
                out.push(acp);
            }
        }
    }

    if let Some(base) = gemini_base.as_ref() {
        out.extend(discover_antigravity_slot_dirs(&base.join("sessions")));
    }
    if let Some(h) = home {
        let default_gemini = h.join(".gemini");
        if gemini_base.as_ref() != Some(&default_gemini) {
            out.extend(discover_antigravity_slot_dirs(
                &default_gemini.join("sessions"),
            ));
        }
    }

    dedupe_paths(out, is_win)
}

/// 若手动配置的 `usage_dirs["antigravity"]` 指向父级槽位容器（如 `.../orca/agy-sessions`），自动展开有效子槽位。
pub fn expand_antigravity_override_roots(roots: &[PathBuf], is_windows: bool) -> Vec<PathBuf> {
    let mut out = Vec::with_capacity(roots.len());
    for root in roots {
        let base_is_brain = root
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.eq_ignore_ascii_case("brain"));
        if !base_is_brain && !is_antigravity_store_dir(root) && root.is_dir() {
            let slots = discover_antigravity_slot_dirs(root);
            if !slots.is_empty() {
                out.extend(slots);
                continue;
            }
        }
        out.push(root.clone());
    }
    dedupe_paths(out, is_windows)
}

/// 从指定 WSL UNC 根路径（如 `\\wsl.localhost` 或 `\\wsl$`）枚举非 Docker 发行版下的用户主目录。
pub fn discover_wsl_homes_from_base(wsl_root: &Path) -> Vec<PathBuf> {
    let Ok(distros) = fs::read_dir(wsl_root) else {
        return Vec::new();
    };
    let mut homes = Vec::new();
    for distro_entry in distros.flatten() {
        let distro_name = distro_entry.file_name();
        let Some(distro_str) = distro_name.to_str() else {
            continue;
        };
        if distro_str.is_empty() || distro_str.to_ascii_lowercase().starts_with("docker-desktop") {
            continue;
        }
        let distro_path = distro_entry.path();
        if !fs::metadata(&distro_path).is_ok_and(|m| m.is_dir()) {
            continue;
        }
        let home_parent = distro_path.join("home");
        let Ok(users) = fs::read_dir(&home_parent) else {
            continue;
        };
        for user_entry in users.flatten() {
            let user_name = user_entry.file_name();
            let Some(user_str) = user_name.to_str() else {
                continue;
            };
            if user_str.is_empty() || user_str.starts_with('.') {
                continue;
            }
            let user_path = user_entry.path();
            if fs::metadata(&user_path).is_ok_and(|m| m.is_dir()) {
                homes.push(user_path);
            }
        }
    }
    homes.sort();
    homes.dedup();
    homes
}

/// 按主备根路径探测 WSL 主目录：仅当主根路径（`\\wsl.localhost`）发现 0 个目录时才回落探测备选根路径（`\\wsl$`）。
pub fn discover_wsl_homes_with_fallback(primary_root: &Path, fallback_root: &Path) -> Vec<PathBuf> {
    let primary = discover_wsl_homes_from_base(primary_root);
    if !primary.is_empty() {
        return primary;
    }
    discover_wsl_homes_from_base(fallback_root)
}

/// 带 5 分钟进程内缓存的 Windows WSL UNC 主目录探测入口。
pub fn discover_wsl_homes_cached() -> Vec<PathBuf> {
    if !cfg!(target_os = "windows") {
        return Vec::new();
    }
    let cache_lock = WSL_HOME_CACHE.get_or_init(|| Mutex::new(None));
    if let Ok(guard) = cache_lock.lock() {
        if let Some(entry) = guard.as_ref() {
            if entry.captured_at.elapsed() < WSL_CACHE_TTL {
                return entry.homes.clone();
            }
        }
    }

    let discovered = discover_wsl_homes_with_fallback(
        Path::new(r"\\wsl.localhost"),
        Path::new(r"\\wsl$"),
    );

    if let Ok(mut guard) = cache_lock.lock() {
        *guard = Some(WslCacheEntry {
            captured_at: Instant::now(),
            homes: discovered.clone(),
        });
    }
    discovered
}

/// 根据 `usage_wsl_mode` 合并原生宿主目录与 WSL 跨子系统目录。
pub fn merge_native_and_wsl_roots(
    mode: &str,
    native_roots: Vec<PathBuf>,
    wsl_roots: Vec<PathBuf>,
    is_windows: bool,
) -> Vec<PathBuf> {
    let normalized = mode.trim().to_ascii_lowercase();
    match normalized.as_str() {
        "native-only" | "native" | "off" | "disabled" | "none" => {
            dedupe_paths(native_roots, is_windows)
        }
        "wsl-only" | "wsl" => dedupe_paths(wsl_roots, is_windows),
        "wsl-first" => {
            if wsl_roots.iter().any(|p| p.exists()) {
                dedupe_paths(wsl_roots, is_windows)
            } else {
                dedupe_paths(native_roots, is_windows)
            }
        }
        "native-first" => {
            if native_roots.iter().any(|p| p.exists()) {
                dedupe_paths(native_roots, is_windows)
            } else {
                dedupe_paths(wsl_roots, is_windows)
            }
        }
        _ => {
            let mut combined = Vec::with_capacity(native_roots.len() + wsl_roots.len());
            combined.extend(native_roots);
            combined.extend(wsl_roots);
            dedupe_paths(combined, is_windows)
        }
    }
}

/// 生成 VS Code 家族编辑器及远程开发服务下的插件 `tasks` 目录列表（供 Cline / Roo / Kilo 使用）。
pub fn vscode_global_storage_task_roots(
    goos: &str,
    home: &Path,
    app_data: Option<&str>,
    ext_id: &str,
) -> Vec<PathBuf> {
    const EDITORS: [&str; 5] = ["Code", "Code - Insiders", "Cursor", "Windsurf", "VSCodium"];
    const REMOTE_SERVERS: [&str; 3] = [
        ".vscode-server",
        ".vscode-server-insiders",
        ".cursor-server",
    ];

    let mut out = Vec::with_capacity(8);
    if goos.eq_ignore_ascii_case("windows") {
        let base = app_data
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("AppData").join("Roaming"));
        for editor in EDITORS {
            out.push(
                base.join(editor)
                    .join("User")
                    .join("globalStorage")
                    .join(ext_id)
                    .join("tasks"),
            );
        }
    } else if goos.eq_ignore_ascii_case("darwin") {
        let base = home.join("Library").join("Application Support");
        for editor in EDITORS {
            out.push(
                base.join(editor)
                    .join("User")
                    .join("globalStorage")
                    .join(ext_id)
                    .join("tasks"),
            );
        }
    } else {
        let base = home.join(".config");
        for editor in EDITORS {
            out.push(
                base.join(editor)
                    .join("User")
                    .join("globalStorage")
                    .join(ext_id)
                    .join("tasks"),
            );
        }
    }

    for srv in REMOTE_SERVERS {
        out.push(
            home.join(srv)
                .join("data")
                .join("User")
                .join("globalStorage")
                .join(ext_id)
                .join("tasks"),
        );
    }
    out
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::{
        default_antigravity_roots, discover_wsl_homes_with_fallback,
        expand_antigravity_override_roots, merge_native_and_wsl_roots, orca_claude_project_roots,
        orca_user_data_dirs,
    };

    #[test]
    fn wsl_discovery_skips_docker_desktop_and_falls_back_to_wsl_dollar(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let tmp = tempfile::tempdir()?;
        let primary = tmp.path().join("wsl_localhost");
        let fallback = tmp.path().join("wsl_dollar");

        fs::create_dir_all(
            primary
                .join("docker-desktop")
                .join("home")
                .join("dockeruser"),
        )?;
        fs::create_dir_all(
            primary
                .join("docker-desktop-data")
                .join("home")
                .join("datauser"),
        )?;
        fs::create_dir_all(fallback.join("Ubuntu-24.04").join("home").join("alice"))?;
        fs::create_dir_all(fallback.join("Ubuntu-24.04").join("home").join(".hidden"))?;

        // 主根路径仅有 docker-desktop* 时结果为空，应自动回落到 \\wsl$。
        let fallback_homes = discover_wsl_homes_with_fallback(&primary, &fallback);
        assert_eq!(
            fallback_homes,
            vec![fallback.join("Ubuntu-24.04").join("home").join("alice")]
        );

        // 主根路径存在真实发行版时直接返回，不再合并 \\wsl$ 造成重复。
        fs::create_dir_all(primary.join("Debian").join("home").join("bob"))?;
        let primary_homes = discover_wsl_homes_with_fallback(&primary, &fallback);
        assert_eq!(
            primary_homes,
            vec![primary.join("Debian").join("home").join("bob")]
        );

        let merged_only = merge_native_and_wsl_roots(
            "wsl-only",
            vec![tmp.path().join("native")],
            primary_homes.clone(),
            false,
        );
        assert_eq!(merged_only, primary_homes);
        Ok(())
    }

    #[test]
    fn orca_multi_account_discovery_and_antigravity_slot_expansion(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let tmp = tempfile::tempdir()?;
        let home = tmp.path().join("home");
        let default_claude = home.join(".claude").join("projects");
        fs::create_dir_all(&default_claude)?;

        let orca = home.join(".local").join("share").join("orca");
        let isolated_acct = orca
            .join("claude-accounts")
            .join("acct-1")
            .join("home")
            .join("projects");
        fs::create_dir_all(&isolated_acct)?;

        #[cfg(unix)]
        {
            let link_parent = orca.join("claude-profiles").join("default").join("home");
            fs::create_dir_all(&link_parent)?;
            std::os::unix::fs::symlink(&default_claude, link_parent.join("projects"))?;
        }

        let user_dirs = orca_user_data_dirs("linux", Some(&home), None, None, None);
        assert!(user_dirs.contains(&orca));

        let claude_roots = orca_claude_project_roots(
            "linux",
            Some(&home),
            None,
            None,
            None,
            std::slice::from_ref(&default_claude),
        );
        assert_eq!(claude_roots, vec![isolated_acct]);

        let agy_container = orca.join("agy-sessions");
        let valid_slot = agy_container.join("slot-a");
        fs::create_dir_all(valid_slot.join("brain"))?;
        fs::create_dir_all(agy_container.join("empty-slot"))?;
        fs::create_dir_all(agy_container.join(".hidden-slot").join("brain"))?;

        let agy_roots = default_antigravity_roots("linux", Some(&home), None, None, None, None);
        assert!(agy_roots.contains(&valid_slot));

        let expanded =
            expand_antigravity_override_roots(std::slice::from_ref(&agy_container), false);
        assert_eq!(expanded, vec![valid_slot]);
        Ok(())
    }
}
