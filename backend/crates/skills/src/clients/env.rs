//! 跨平台技能运行环境（原生宿主目录、环境变量覆写、Orca 多账号数据目录、WSL 发行版发现与规范路径键）。

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use core_types::skill::{SkillCustomClientConfig, SKILL_DEFAULT_DATA_DIR_REL};
use foldhash::{HashSet, HashSetExt};
use serde::{Deserialize, Serialize};

use crate::hash::has_windows_drive_prefix;

pub const CENTRAL_SKILLS_DIR_ENV: &str = "QINGYA_SKILLS_DIR";
pub const LEGACY_CENTRAL_SKILLS_DIR_REL: &str = ".agent-status/skills";

/// WSL 目标发现模式。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum WslMode {
    #[default]
    Both,
    NativeOnly,
    WslOnly,
}

impl WslMode {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "native-only" | "native" | "off" | "disabled" | "none" => Self::NativeOnly,
            "wsl-only" | "wsl" => Self::WslOnly,
            _ => Self::Both,
        }
    }
}

/// 从 Windows 宿主机可见的一个 WSL 发行版用户家目录。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WslHome {
    pub distro: String,
    pub user: String,
    pub home_dir: String,
}

/// 用于解析跨平台代理技能目录、环境变量覆写、Orca 多账号与 WSL 目标的运行环境（测试可直接注入）。
#[derive(Debug, Clone, Default)]
pub struct SkillEnv {
    pub home_dir: String,
    pub app_data_dir: String,
    pub xdg_config_home: String,
    /// `"linux"` / `"macos"` / `"darwin"` / `"windows"`
    pub target_os: String,
    /// 注入的环境变量表；若 `inherit_host_env == false` 则绝不读取宿主机环境变量。
    pub env_vars: BTreeMap<String, String>,
    pub inherit_host_env: bool,
    pub custom_clients: Vec<SkillCustomClientConfig>,
    pub wsl_homes: Vec<WslHome>,
    pub orca_data_dirs: Vec<String>,
    pub central_skills_dir: Option<String>,
    pub wsl_mode: WslMode,
}

impl SkillEnv {
    /// 自动探测当前宿主机的家目录、配置目录、环境变量与 Windows->WSL 家目录。
    pub fn detect() -> Self {
        let host_os = host_os_name().to_owned();
        let home = detect_host_home_dir();
        let app_data = detect_host_app_data_dir(&host_os, &home);
        let xdg = std::env::var("XDG_CONFIG_HOME")
            .ok()
            .map(|s| s.trim().to_owned())
            .unwrap_or_default();
        let wsl_homes = if host_os == "windows" {
            discover_wsl_homes()
        } else {
            Vec::new()
        };
        Self {
            home_dir: home,
            app_data_dir: app_data,
            xdg_config_home: xdg,
            target_os: host_os,
            env_vars: BTreeMap::new(),
            inherit_host_env: true,
            custom_clients: Vec::new(),
            wsl_homes,
            orca_data_dirs: Vec::new(),
            central_skills_dir: None,
            wsl_mode: WslMode::Both,
        }
    }

    /// 构造隔离的测试/模拟环境（不继承宿主机环境变量）。
    pub fn isolated(target_os: &str, home_dir: impl Into<String>) -> Self {
        Self {
            home_dir: home_dir.into(),
            target_os: normalize_os_name(target_os).to_owned(),
            inherit_host_env: false,
            wsl_mode: WslMode::Both,
            ..Self::default()
        }
    }

    /// 返回规范化后的目标操作系统名（`"linux"` / `"darwin"` / `"windows"`）。
    pub fn effective_os(&self) -> String {
        let norm = normalize_os_name(&self.target_os);
        if norm.is_empty() {
            host_os_name().to_owned()
        } else {
            norm.to_owned()
        }
    }

    /// 读取环境变量值（优先注入表；仅在允许继承宿主机环境时回退 `std::env::var`）。
    pub fn lookup_env(&self, key: &str) -> String {
        let k = key.trim();
        if k.is_empty() {
            return String::new();
        }
        if let Some(v) = self.env_vars.get(k) {
            return v.trim().to_owned();
        }
        if self.inherit_host_env {
            return std::env::var(k)
                .ok()
                .map(|s| s.trim().to_owned())
                .unwrap_or_default();
        }
        String::new()
    }

    /// 归一化内部字段，确保 `app_data_dir`、`xdg_config_home` 与 `wsl_homes` 完备。
    pub fn normalized(&self) -> Self {
        let mut out = self.clone();
        let os_provided = !out.target_os.trim().is_empty();
        let home_provided = !out.home_dir.trim().is_empty();

        if !os_provided {
            out.target_os = host_os_name().to_owned();
        } else {
            out.target_os = normalize_os_name(&out.target_os).to_owned();
        }

        if !home_provided {
            if out.inherit_host_env || (!os_provided && out.env_vars.is_empty()) {
                out.inherit_host_env = true;
                out.home_dir = detect_host_home_dir();
            }
        } else {
            out.home_dir = out.home_dir.trim().to_owned();
        }

        if out.xdg_config_home.trim().is_empty() {
            out.xdg_config_home = out.lookup_env("XDG_CONFIG_HOME");
        } else {
            out.xdg_config_home = out.xdg_config_home.trim().to_owned();
        }

        if out.app_data_dir.trim().is_empty() {
            if !out.home_dir.is_empty() {
                out.app_data_dir = default_app_data_dir(&out.target_os, &out.home_dir);
            }
        } else {
            out.app_data_dir = out.app_data_dir.trim().to_owned();
        }

        out.wsl_homes = out
            .wsl_homes
            .into_iter()
            .filter_map(normalize_wsl_home)
            .collect();
        out
    }
}

pub fn host_os_name() -> &'static str {
    if cfg!(target_os = "windows") {
        "windows"
    } else if cfg!(target_os = "macos") {
        "darwin"
    } else {
        "linux"
    }
}

fn normalize_os_name(raw: &str) -> &str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "windows" | "win" | "win32" => "windows",
        "darwin" | "macos" | "osx" => "darwin",
        "linux" => "linux",
        "" => "",
        _ => "linux",
    }
}

fn detect_host_home_dir() -> String {
    #[cfg(windows)]
    {
        if let Ok(v) = std::env::var("USERPROFILE") {
            let t = v.trim();
            if !t.is_empty() {
                return t.to_owned();
            }
        }
    }
    if let Ok(v) = std::env::var("HOME") {
        let t = v.trim();
        if !t.is_empty() {
            return t.to_owned();
        }
    }
    if let Ok(v) = std::env::var("USERPROFILE") {
        let t = v.trim();
        if !t.is_empty() {
            return t.to_owned();
        }
    }
    String::new()
}

fn detect_host_app_data_dir(host_os: &str, home: &str) -> String {
    if host_os == "windows" {
        if let Ok(v) = std::env::var("APPDATA") {
            let t = v.trim();
            if !t.is_empty() {
                return t.to_owned();
            }
        }
    }
    if host_os == "linux" {
        if let Ok(v) = std::env::var("XDG_CONFIG_HOME") {
            let t = v.trim();
            if !t.is_empty() {
                return t.to_owned();
            }
        }
    }
    if home.is_empty() {
        return String::new();
    }
    default_app_data_dir(host_os, home)
}

pub fn default_app_data_dir(target_os: &str, home_dir: &str) -> String {
    match target_os {
        "darwin" => join_os_path(target_os, home_dir, &["Library", "Application Support"]),
        "windows" => join_os_path(target_os, home_dir, &["AppData", "Roaming"]),
        _ => join_os_path(target_os, home_dir, &[".config"]),
    }
}

pub fn effective_xdg_config_home(nenv: &SkillEnv) -> String {
    if !nenv.xdg_config_home.is_empty() {
        return expand_user_path(nenv, &nenv.xdg_config_home);
    }
    if nenv.home_dir.is_empty() {
        return String::new();
    }
    join_os_path(&nenv.target_os, &nenv.home_dir, &[".config"])
}

/// 按「显式参数 > `SkillEnv.central_skills_dir` > `QINGYA_SKILLS_DIR` > `~/.qingya/skills`（兼容旧 `~/.agent-status/skills` 回退）」解析中央库目录。
pub fn resolve_central_skills_dir(env: &SkillEnv, override_dir: Option<&str>) -> String {
    let nenv = env.normalized();
    if let Some(v) = override_dir.map(str::trim).filter(|s| !s.is_empty()) {
        return expand_user_path(&nenv, v);
    }
    if let Some(v) = nenv
        .central_skills_dir
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return expand_user_path(&nenv, v);
    }
    let from_env = nenv.lookup_env(CENTRAL_SKILLS_DIR_ENV);
    if !from_env.is_empty() {
        return expand_user_path(&nenv, &from_env);
    }
    if nenv.home_dir.is_empty() {
        return String::new();
    }
    let primary = join_os_path(
        &nenv.target_os,
        &nenv.home_dir,
        &SKILL_DEFAULT_DATA_DIR_REL.split('/').collect::<Vec<_>>(),
    );
    if dir_exists(&primary) {
        return primary;
    }
    let legacy = join_os_path(
        &nenv.target_os,
        &nenv.home_dir,
        &LEGACY_CENTRAL_SKILLS_DIR_REL.split('/').collect::<Vec<_>>(),
    );
    if dir_exists(&legacy) {
        return legacy;
    }
    primary
}

pub fn central_store_dir(skills_data_dir: &str) -> String {
    let base = skills_data_dir.trim();
    if base.is_empty() {
        return String::new();
    }
    let os = if looks_like_windows_path(base) {
        "windows"
    } else {
        host_os_name()
    };
    join_os_path(os, base, &["store"])
}

pub fn central_snapshots_dir(skills_data_dir: &str) -> String {
    let base = skills_data_dir.trim();
    if base.is_empty() {
        return String::new();
    }
    let os = if looks_like_windows_path(base) {
        "windows"
    } else {
        host_os_name()
    };
    join_os_path(os, base, &["snapshots"])
}

pub fn central_ownership_path(skills_data_dir: &str) -> String {
    let base = skills_data_dir.trim();
    if base.is_empty() {
        return String::new();
    }
    let os = if looks_like_windows_path(base) {
        "windows"
    } else {
        host_os_name()
    };
    join_os_path(os, base, &["ownership.json"])
}

/// 返回指定环境下 Orca 用户数据目录候选列表。
pub fn effective_orca_data_dirs(env: &SkillEnv) -> Vec<String> {
    let nenv = env.normalized();
    let mut out = Vec::new();
    let mut seen: HashSet<String> = HashSet::with_capacity(8);
    let mut add = |p: String| {
        let trimmed = p.trim();
        if trimmed.is_empty() {
            return;
        }
        let key = normalize_compare_path(trimmed, &nenv.target_os);
        if seen.insert(key) {
            out.push(trimmed.to_owned());
        }
    };

    for dir in &nenv.orca_data_dirs {
        add(expand_user_path(&nenv, dir));
    }
    let env_orca = nenv.lookup_env("ORCA_USER_DATA_PATH");
    if !env_orca.is_empty() {
        add(expand_user_path(&nenv, &env_orca));
    }
    if nenv.home_dir.is_empty() {
        return out;
    }

    match nenv.target_os.as_str() {
        "windows" => {
            if !nenv.app_data_dir.is_empty() {
                add(join_os_path(&nenv.target_os, &nenv.app_data_dir, &["orca"]));
            } else {
                add(join_os_path(
                    &nenv.target_os,
                    &nenv.home_dir,
                    &["AppData", "Roaming", "orca"],
                ));
            }
            add(join_os_path(&nenv.target_os, &nenv.home_dir, &[".orca"]));
        }
        "darwin" => {
            add(join_os_path(
                &nenv.target_os,
                &nenv.home_dir,
                &["Library", "Application Support", "orca"],
            ));
            add(join_os_path(&nenv.target_os, &nenv.home_dir, &[".orca"]));
        }
        _ => {
            if !nenv.xdg_config_home.is_empty() {
                add(join_os_path(
                    &nenv.target_os,
                    &nenv.xdg_config_home,
                    &["orca"],
                ));
                add(join_os_path(
                    &nenv.target_os,
                    &nenv.xdg_config_home,
                    &["Orca"],
                ));
            }
            add(join_os_path(
                &nenv.target_os,
                &nenv.home_dir,
                &[".config", "orca"],
            ));
            add(join_os_path(
                &nenv.target_os,
                &nenv.home_dir,
                &[".config", "Orca"],
            ));
            add(join_os_path(&nenv.target_os, &nenv.home_dir, &[".orca"]));
            add(join_os_path(
                &nenv.target_os,
                &nenv.home_dir,
                &[".local", "share", "orca"],
            ));
        }
    }
    out
}

struct WslHomeCache {
    cached_at: Instant,
    homes: Vec<WslHome>,
}

static WSL_HOME_CACHE: OnceLock<Mutex<Option<WslHomeCache>>> = OnceLock::new();

/// 在 Windows 宿主机探测 `\\wsl.localhost`（回退 `\\wsl$`）及 `wsl.exe -l -q` 下的 Linux 用户家目录（5 分钟缓存）。
pub fn discover_wsl_homes() -> Vec<WslHome> {
    if host_os_name() != "windows" {
        return Vec::new();
    }
    let lock = WSL_HOME_CACHE.get_or_init(|| Mutex::new(None));
    if let Ok(guard) = lock.lock() {
        if let Some(ref entry) = *guard {
            if entry.cached_at.elapsed() < Duration::from_secs(5 * 60) {
                return entry.homes.clone();
            }
        }
    }

    let mut homes = discover_wsl_homes_from_base(Path::new(r"\\wsl.localhost"));
    if homes.is_empty() {
        homes = discover_wsl_homes_from_base(Path::new(r"\\wsl$"));
    }
    if homes.is_empty() {
        homes = discover_wsl_homes_via_wsl_cli();
    }

    if let Ok(mut guard) = lock.lock() {
        *guard = Some(WslHomeCache {
            cached_at: Instant::now(),
            homes: homes.clone(),
        });
    }
    homes
}

fn discover_wsl_homes_via_wsl_cli() -> Vec<WslHome> {
    let Ok(out) = std::process::Command::new("wsl.exe")
        .args(["-l", "-q"])
        .output()
    else {
        return Vec::new();
    };
    if !out.status.success() {
        return Vec::new();
    }
    let distros = parse_wsl_list_output(&out.stdout);
    let mut homes = Vec::new();
    for distro in distros {
        let base_localhost = format!(r"\\wsl.localhost\{distro}\home");
        let base_legacy = format!(r"\\wsl$\{distro}\home");
        let base = if dir_exists(&base_localhost) {
            base_localhost
        } else if dir_exists(&base_legacy) {
            base_legacy
        } else {
            continue;
        };
        if let Ok(users) = fs::read_dir(&base) {
            for entry_res in users {
                let Ok(ent) = entry_res else {
                    continue;
                };
                let user = ent.file_name().to_string_lossy().into_owned();
                if user.starts_with('.') {
                    continue;
                }
                let p = ent.path();
                if fs::metadata(&p).is_ok_and(|m| m.is_dir()) {
                    homes.push(WslHome {
                        distro: distro.clone(),
                        user,
                        home_dir: p.to_string_lossy().into_owned(),
                    });
                }
            }
        }
    }
    homes
}

/// 解析 `wsl.exe -l -q` 输出（兼容 Windows UTF-16LE 与 UTF-8），自动跳过 `docker-desktop*`。
pub fn parse_wsl_list_output(raw: &[u8]) -> Vec<String> {
    let decoded = if raw.len() >= 2 && raw.contains(&0_u8) {
        let mut units = Vec::with_capacity(raw.len() / 2);
        let mut chunks = raw.chunks_exact(2);
        for pair in &mut chunks {
            let lo = pair.first().copied().unwrap_or(0);
            let hi = pair.get(1).copied().unwrap_or(0);
            units.push(u16::from_le_bytes([lo, hi]));
        }
        String::from_utf16_lossy(&units)
    } else {
        String::from_utf8_lossy(raw).into_owned()
    };

    decoded
        .trim_start_matches('\u{FEFF}')
        .lines()
        .map(|l| l.trim().trim_matches('\0'))
        .filter(|l| !l.is_empty() && !l.starts_with("docker-desktop") && !l.starts_with('.'))
        .map(str::to_owned)
        .collect()
}

/// 从指定 WSL 挂载根目录枚举 `<distro>/home/<user>` 列表（跨平台可单测）。
pub fn discover_wsl_homes_from_base(wsl_root: &Path) -> Vec<WslHome> {
    let Ok(distros) = fs::read_dir(wsl_root) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    for d_res in distros {
        let Ok(d) = d_res else {
            continue;
        };
        let distro_name = d.file_name().to_string_lossy().into_owned();
        if distro_name.starts_with("docker-desktop") || distro_name.starts_with('.') {
            continue;
        }
        let distro_path = d.path();
        if !fs::metadata(&distro_path).is_ok_and(|m| m.is_dir()) {
            continue;
        }
        let home_root = distro_path.join("home");
        let Ok(users) = fs::read_dir(&home_root) else {
            continue;
        };
        for u_res in users {
            let Ok(u) = u_res else {
                continue;
            };
            let user_name = u.file_name().to_string_lossy().into_owned();
            if user_name.starts_with('.') {
                continue;
            }
            let user_path = u.path();
            if !fs::metadata(&user_path).is_ok_and(|m| m.is_dir()) {
                continue;
            }
            let user_str = user_path.to_string_lossy().into_owned();
            let key = normalize_compare_path(&user_str, "windows");
            if seen.insert(key) {
                out.push(WslHome {
                    distro: distro_name.clone(),
                    user: user_name,
                    home_dir: user_str,
                });
            }
        }
    }

    out.sort_by(|a, b| {
        a.distro
            .cmp(&b.distro)
            .then_with(|| a.user.cmp(&b.user))
            .then_with(|| a.home_dir.cmp(&b.home_dir))
    });
    out
}

/// 判断路径是否位于 Windows 访问 WSL 的跨文件系统边界 UNC 路径下。
pub fn is_cross_boundary_wsl_path(raw: &str) -> bool {
    let norm = normalize_slash_path(raw).to_ascii_lowercase();
    norm.starts_with("//wsl.localhost/") || norm.starts_with("//wsl$/")
}

/// 解析 `\\wsl.localhost\<distro>\home\<user>` 或 `\\wsl$\<distro>\home\<user>`。
pub fn parse_wsl_home_path(raw: &str) -> Option<WslHome> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let norm = normalize_slash_path(trimmed);
    let low = norm.to_ascii_lowercase();
    let rest = if low.starts_with("//wsl.localhost/") {
        norm.get("//wsl.localhost/".len()..)?
    } else if low.starts_with("//wsl$/") {
        norm.get("//wsl$/".len()..)?
    } else {
        return None;
    };
    let parts: Vec<&str> = rest.split('/').collect();
    let distro = *parts.first()?;
    let home_seg = *parts.get(1)?;
    let user = *parts.get(2)?;
    if distro.is_empty() || !home_seg.eq_ignore_ascii_case("home") || user.is_empty() {
        return None;
    }
    Some(WslHome {
        distro: distro.to_owned(),
        user: user.to_owned(),
        home_dir: trimmed.to_owned(),
    })
}

fn normalize_wsl_home(input: WslHome) -> Option<WslHome> {
    let home = input.home_dir.trim();
    if home.is_empty() {
        return None;
    }
    let mut out = WslHome {
        distro: input.distro.trim().to_owned(),
        user: input.user.trim().to_owned(),
        home_dir: home.to_owned(),
    };
    if let Some(parsed) = parse_wsl_home_path(home) {
        if out.distro.is_empty() {
            out.distro = parsed.distro;
        }
        if out.user.is_empty() {
            out.user = parsed.user;
        }
    }
    if out.distro.is_empty() {
        out.distro = "wsl".to_owned();
    }
    if out.user.is_empty() {
        out.user = os_path_base(home);
    }
    Some(out)
}

pub fn expand_user_path(nenv: &SkillEnv, raw: &str) -> String {
    let s = raw.trim();
    if s.is_empty() {
        return String::new();
    }
    if s == "~" {
        return nenv.home_dir.clone();
    }
    if let Some(rest) = s.strip_prefix("~/").or_else(|| s.strip_prefix("~\\")) {
        if nenv.home_dir.is_empty() {
            return s.to_owned();
        }
        return join_os_path(&nenv.target_os, &nenv.home_dir, &[rest]);
    }
    s.to_owned()
}

pub fn looks_like_windows_path(p: &str) -> bool {
    p.contains('\\') || has_windows_drive_prefix(p)
}

pub fn is_absolute_cross_platform_path(p: &str) -> bool {
    let s = p.trim();
    if s.is_empty() {
        return false;
    }
    Path::new(s).is_absolute()
        || s.starts_with('/')
        || s.starts_with("\\\\")
        || (has_windows_drive_prefix(s) && matches!(s.as_bytes().get(2), Some(b'\\' | b'/')))
}

/// 按目标 OS 与基础路径风格拼接跨平台路径。
pub fn join_os_path(target_os: &str, base: &str, elems: &[&str]) -> String {
    let use_win_sep =
        looks_like_windows_path(base) || (target_os == "windows" && host_os_name() == "windows");
    if use_win_sep {
        let mut parts: Vec<String> = Vec::with_capacity(elems.len() + 1);
        let b = base.replace('/', "\\");
        let b_trimmed = b.trim_end_matches('\\');
        if !b_trimmed.is_empty() {
            parts.push(b_trimmed.to_owned());
        }
        for el in elems {
            let cleaned = el.replace('/', "\\");
            let trimmed = cleaned.trim_matches('\\');
            if !trimmed.is_empty() {
                parts.push(trimmed.to_owned());
            }
        }
        return parts.join("\\");
    }

    let mut combined = base.replace('\\', "/");
    for el in elems {
        let norm = el.replace('\\', "/");
        if !norm.is_empty() {
            if !combined.ends_with('/') {
                combined.push('/');
            }
            combined.push_str(norm.trim_start_matches('/'));
        }
    }
    clean_posix_path(&combined)
}

fn clean_posix_path(raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let is_abs = raw.starts_with('/');
    let mut stack: Vec<&str> = Vec::new();
    for seg in raw.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            if let Some(last) = stack.last() {
                if *last != ".." {
                    let _ = stack.pop();
                    continue;
                }
            }
            if !is_abs {
                stack.push("..");
            }
        } else {
            stack.push(seg);
        }
    }
    if is_abs {
        format!("/{}", stack.join("/"))
    } else if stack.is_empty() {
        ".".to_owned()
    } else {
        stack.join("/")
    }
}

/// 统一将路径转为正斜杠形式，去除 `\\?\` 前缀与尾部多余斜杠，保留 UNC 前导双斜杠。
pub fn normalize_slash_path(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let mut s = trimmed.replace('\\', "/");
    if let Some(stripped) = s.strip_prefix("//?/") {
        s = stripped.to_owned();
    }
    if let Some(rest) = s.strip_prefix("//") {
        let mut r = rest.to_owned();
        while r.contains("//") {
            r = r.replace("//", "/");
        }
        s = format!("//{r}");
    } else {
        while s.contains("//") {
            s = s.replace("//", "/");
        }
    }
    let is_win_drive_root =
        s.len() == 3 && has_windows_drive_prefix(&s) && s.ends_with('/');
    if s.len() > 1 && !is_win_drive_root {
        s = s.trim_end_matches('/').to_owned();
    }
    s
}

/// 生成用于白名单比对与目录去重的规范化比较键。
pub fn normalize_compare_path(raw: &str, target_os: &str) -> String {
    let s = normalize_slash_path(raw);
    if s.is_empty() {
        return String::new();
    }
    if target_os.eq_ignore_ascii_case("windows") || is_cross_boundary_wsl_path(&s) {
        return s.to_ascii_lowercase();
    }
    if has_windows_drive_prefix(&s) {
        if let (Some(first), Some(rest)) = (s.get(..1), s.get(1..)) {
            return format!("{}{}", first.to_ascii_lowercase(), rest);
        }
    }
    s
}

/// 解析目录真实路径（若尚不存在则向上回溯最近存在的祖先目录解析软链），生成平台一致的去重键。
pub fn canonical_dir_key(raw: &str, target_os: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if host_os_name() != "windows" && looks_like_windows_path(trimmed) {
        return normalize_compare_path(trimmed, "windows");
    }
    let p = Path::new(trimmed);
    if let Ok(resolved) = fs::canonicalize(p) {
        return normalize_compare_path(&resolved.to_string_lossy(), target_os);
    }
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    let mut cur = p.to_path_buf();
    while let Some(parent) = cur.parent() {
        if parent == cur {
            break;
        }
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        cur = parent.to_path_buf();
        if let Ok(mut resolved) = fs::canonicalize(&cur) {
            for seg in tail.iter().rev() {
                resolved.push(seg);
            }
            return normalize_compare_path(&resolved.to_string_lossy(), target_os);
        }
    }
    normalize_compare_path(trimmed, target_os)
}

pub fn has_parent_traversal(raw: &str) -> bool {
    if raw.contains('\0') {
        return true;
    }
    raw.replace('\\', "/").split('/').any(|seg| seg == "..")
}

pub fn path_exists(p: &str) -> bool {
    !p.trim().is_empty() && fs::metadata(p).is_ok()
}

pub fn dir_exists(p: &str) -> bool {
    !p.trim().is_empty() && fs::metadata(p).is_ok_and(|m| m.is_dir())
}

pub fn file_exists(p: &str) -> bool {
    !p.trim().is_empty() && fs::metadata(p).is_ok_and(|m| m.is_file())
}

pub fn os_path_base(p: &str) -> String {
    let norm = normalize_slash_path(p);
    if norm.is_empty() {
        return String::new();
    }
    norm.rsplit('/').next().unwrap_or("").to_owned()
}
