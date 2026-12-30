//! 轻芽变更集（Changesets）与版本发布辅助工具（零外部依赖，纯标准库实现）。
//! 用法：
//! - `cargo xtask change <patch|minor|major> "<一句话说明>" --area <模块> [--behavior] [--highlight 1..4 --title "<标题>"] [--issues 12,34]`
//! - `cargo xtask status`
//! - `cargo xtask version [--dry-run] [--version X.Y.Z]`
//! - `cargo xtask notes <tag-or-version>`
//! - `cargo xtask verify-tag <tag>`

use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{SystemTime, UNIX_EPOCH};

const AREAS: &[(&str, &str)] = &[
    ("monitoring", "监控与会话"),
    ("usage", "用量与调用记录"),
    ("workspace", "工作区装配"),
    ("updates", "设置与更新"),
    ("collector", "采集端与兼容性"),
];

const CHANGELOG_HEADER: &str = "# 更新日志\n\n由 `cargo xtask version` 根据 `.changeset/` 中的变更集生成，并同步内置到客户端「设置 › 关于与更新 › 更新日志」。\n";

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Bump {
    Patch,
    Minor,
    Major,
}

impl Bump {
    fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim() {
            "patch" => Ok(Self::Patch),
            "minor" => Ok(Self::Minor),
            "major" => Ok(Self::Major),
            other => Err(format!("未知变更级别：{other}（可选 patch / minor / major）")),
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Patch => "patch",
            Self::Minor => "minor",
            Self::Major => "major",
        }
    }

    fn badge(self) -> &'static str {
        match self {
            Self::Patch => "修复",
            Self::Minor | Self::Major => "新增",
        }
    }
}

#[derive(Debug, Clone)]
struct Changeset {
    path: PathBuf,
    bump: Bump,
    area: String,
    issues: Vec<u64>,
    behavior: bool,
    highlight: Option<u8>,
    title: Option<String>,
    text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Semver {
    major: u64,
    minor: u64,
    patch: u64,
}

impl Semver {
    fn parse(raw: &str) -> Result<Self, String> {
        let clean = raw.trim().trim_start_matches('v');
        let core = clean.split_once('+').map_or(clean, |(head, _)| head);
        let core = core.split_once('-').map_or(core, |(head, _)| head);
        let mut parts = core.split('.');
        let major = parts
            .next()
            .ok_or_else(|| format!("非法版本号：{raw}"))?
            .parse::<u64>()
            .map_err(|_| format!("非法版本号：{raw}"))?;
        let minor = parts
            .next()
            .ok_or_else(|| format!("非法版本号：{raw}"))?
            .parse::<u64>()
            .map_err(|_| format!("非法版本号：{raw}"))?;
        let patch = parts
            .next()
            .ok_or_else(|| format!("非法版本号：{raw}"))?
            .parse::<u64>()
            .map_err(|_| format!("非法版本号：{raw}"))?;
        if parts.next().is_some() {
            return Err(format!("非法版本号：{raw}"));
        }
        Ok(Self {
            major,
            minor,
            patch,
        })
    }

    fn bump(self, kind: Bump) -> Self {
        match kind {
            Bump::Patch => Self {
                major: self.major,
                minor: self.minor,
                patch: self.patch.saturating_add(1),
            },
            Bump::Minor => Self {
                major: self.major,
                minor: self.minor.saturating_add(1),
                patch: 0,
            },
            Bump::Major => Self {
                major: self.major.saturating_add(1),
                minor: 0,
                patch: 0,
            },
        }
    }

    fn format(self) -> String {
        format!("{}.{}.{}", self.major, self.minor, self.patch)
    }
}

fn repo_root() -> Result<PathBuf, String> {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    // backend/xtask -> repo root
    manifest_dir
        .parent()
        .and_then(Path::parent)
        .map(Path::to_path_buf)
        .ok_or_else(|| String::from("无法定位仓库根目录"))
}

fn area_title(slug: &str) -> Option<&'static str> {
    AREAS
        .iter()
        .find(|(k, _)| *k == slug)
        .map(|(_, title)| *title)
}

fn today_utc() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let days = secs.div_euclid(86_400);
    // Howard Hinnant civil_from_days：无依赖将 UTC 天数转为公历年月日。
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}")
}

fn contains_issue_ref(text: &str) -> bool {
    let bytes = text.as_bytes();
    for (idx, &b) in bytes.iter().enumerate() {
        if b == b'#' {
            if let Some(&next) = bytes.get(idx + 1) {
                if next.is_ascii_digit() {
                    return true;
                }
            }
        }
    }
    false
}

fn validate_user_text(text: &str, context: &str) -> Result<String, String> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(format!("{context}：正文不能为空"));
    }
    if trimmed.contains('\n') || trimmed.contains('\r') {
        return Err(format!("{context}：请写成单行一句话"));
    }
    if contains_issue_ref(trimmed) {
        return Err(format!(
            "{context}：不要把问题编号（如 #123）写进正文，请改用 --issues / issues 字段"
        ));
    }
    let period_count = trimmed.matches('。').count();
    if period_count > 1 || (period_count == 1 && !trimmed.ends_with('。')) {
        return Err(format!("{context}：每条变更集只写一句话，多项改动请拆分文件"));
    }
    Ok(trimmed.to_owned())
}

fn parse_issues_csv(raw: &str) -> Result<Vec<u64>, String> {
    let clean = raw.trim().trim_start_matches('[').trim_end_matches(']');
    if clean.is_empty() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for part in clean.split(',') {
        let item = part.trim().trim_start_matches('#');
        if item.is_empty() {
            continue;
        }
        let num = item
            .parse::<u64>()
            .map_err(|_| format!("非法问题编号：{item}"))?;
        out.push(num);
    }
    Ok(out)
}

fn parse_changeset_file(path: &Path) -> Result<Changeset, String> {
    let raw = fs::read_to_string(path)
        .map_err(|e| format!("读取变更集失败（{}）：{e}", path.display()))?;
    let norm = raw.replace("\r\n", "\n");
    let Some(rest) = norm.strip_prefix("---\n") else {
        return Err(format!("{}：缺少 front matter 起始行 `---`", path.display()));
    };
    let Some((header, body)) = rest.split_once("\n---\n") else {
        return Err(format!("{}：缺少 front matter 结束行 `---`", path.display()));
    };

    let mut bump: Option<Bump> = None;
    let mut area: Option<String> = None;
    let mut issues: Vec<u64> = Vec::new();
    let mut behavior = false;
    let mut highlight: Option<u8> = None;

    for line in header.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Some((key, val)) = trimmed.split_once(':') else {
            return Err(format!("{}：无法解析配置行 `{trimmed}`", path.display()));
        };
        let key = key.trim();
        let val = val.trim();
        match key {
            "default" => bump = Some(Bump::parse(val)?),
            "area" => {
                if area_title(val).is_none() {
                    return Err(format!("{}：未知 area `{val}`", path.display()));
                }
                area = Some(val.to_owned());
            }
            "issues" => issues = parse_issues_csv(val)?,
            "behavior" => {
                behavior = match val {
                    "true" => true,
                    "false" => false,
                    _ => return Err(format!("{}：behavior 必须为 true 或 false", path.display())),
                };
            }
            "highlight" => {
                let n = val
                    .parse::<u8>()
                    .map_err(|_| format!("{}：highlight 必须为 1..4", path.display()))?;
                if !(1..=4).contains(&n) {
                    return Err(format!("{}：highlight 必须为 1..4", path.display()));
                }
                highlight = Some(n);
            }
            _ => {
                return Err(format!("{}：不支持的字段 `{key}`", path.display()));
            }
        }
    }

    let bump = bump.ok_or_else(|| format!("{}：缺少 default 字段", path.display()))?;
    let area = area.ok_or_else(|| format!("{}：缺少 area 字段", path.display()))?;
    let lines: Vec<&str> = body
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    let file_label = path.display().to_string();

    let (title, text) = if highlight.is_some() {
        let Some(first) = lines.first() else {
            return Err(format!("{file_label}：highlight 变更集缺少标题行 `# 标题`"));
        };
        let Some(title_raw) = first.strip_prefix("# ") else {
            return Err(format!("{file_label}：highlight 变更集首行必须以 `# ` 开头"));
        };
        let Some(desc_raw) = lines.get(1) else {
            return Err(format!("{file_label}：highlight 变更集缺少次行说明"));
        };
        if lines.len() > 2 {
            return Err(format!("{file_label}：highlight 变更集仅保留标题行与一句话说明"));
        }
        (
            Some(title_raw.trim().to_owned()),
            validate_user_text(desc_raw, &file_label)?,
        )
    } else {
        if lines.len() != 1 {
            return Err(format!("{file_label}：普通变更集正文必须恰好为一行"));
        }
        let first = lines.first().copied().unwrap_or("");
        (None, validate_user_text(first, &file_label)?)
    };

    Ok(Changeset {
        path: path.to_path_buf(),
        bump,
        area,
        issues,
        behavior,
        highlight,
        title,
        text,
    })
}

fn load_changesets(root: &Path) -> Result<Vec<Changeset>, String> {
    let dir = root.join(".changeset");
    if !dir.is_dir() {
        return Ok(Vec::new());
    }
    let mut files = Vec::new();
    let entries = fs::read_dir(&dir).map_err(|e| format!("读取 .changeset 目录失败：{e}"))?;
    for entry in entries {
        let entry = entry.map_err(|e| format!("遍历 .changeset 失败：{e}"))?;
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("")
            .to_owned();
        if name.eq_ignore_ascii_case("README.md") || !name.ends_with(".md") {
            continue;
        }
        files.push(path);
    }
    files.sort();

    let mut out = Vec::with_capacity(files.len());
    for file in files {
        out.push(parse_changeset_file(&file)?);
    }
    Ok(out)
}

fn read_cargo_version(root: &Path) -> Result<Semver, String> {
    let path = root.join("backend/Cargo.toml");
    let raw = fs::read_to_string(&path).map_err(|e| format!("读取 backend/Cargo.toml 失败：{e}"))?;
    let mut in_workspace_pkg = false;
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') {
            in_workspace_pkg = trimmed == "[workspace.package]";
            continue;
        }
        if in_workspace_pkg {
            if let Some(rest) = trimmed.strip_prefix("version") {
                if let Some(val) = rest.trim().strip_prefix('=') {
                    let clean = val.trim().trim_matches('"');
                    return Semver::parse(clean);
                }
            }
        }
    }
    Err(String::from("未在 backend/Cargo.toml 找到 [workspace.package].version"))
}

fn read_pubspec_version(root: &Path) -> Result<(Semver, u64), String> {
    let path = root.join("mobile/pubspec.yaml");
    let raw = fs::read_to_string(&path).map_err(|e| format!("读取 mobile/pubspec.yaml 失败：{e}"))?;
    for line in raw.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("version:") {
            let val = rest.trim();
            if let Some((ver_part, build_part)) = val.split_once('+') {
                let build = build_part
                    .trim()
                    .parse::<u64>()
                    .map_err(|_| format!("非法 pubspec 构建号：{val}"))?;
                return Ok((Semver::parse(ver_part)?, build));
            }
            return Ok((Semver::parse(val)?, 0));
        }
    }
    Err(String::from("未在 mobile/pubspec.yaml 找到 version 字段"))
}

fn replace_cargo_version(root: &Path, next: Semver) -> Result<(), String> {
    let path = root.join("backend/Cargo.toml");
    let raw = fs::read_to_string(&path).map_err(|e| format!("读取 backend/Cargo.toml 失败：{e}"))?;
    let mut in_workspace_pkg = false;
    let mut replaced = false;
    let mut out = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') {
            in_workspace_pkg = trimmed == "[workspace.package]";
        }
        if !replaced && in_workspace_pkg && trimmed.starts_with("version") && trimmed.contains('=') {
            out.push(format!("version = \"{}\"", next.format()));
            replaced = true;
        } else {
            out.push(line.to_owned());
        }
    }
    if !replaced {
        return Err(String::from("更新 backend/Cargo.toml 版本失败"));
    }
    let mut content = out.join("\n");
    if raw.ends_with('\n') {
        content.push('\n');
    }
    fs::write(&path, content).map_err(|e| format!("写入 backend/Cargo.toml 失败：{e}"))
}

fn replace_pubspec_version(root: &Path, next: Semver, next_build: u64) -> Result<(), String> {
    let path = root.join("mobile/pubspec.yaml");
    let raw = fs::read_to_string(&path).map_err(|e| format!("读取 mobile/pubspec.yaml 失败：{e}"))?;
    let mut replaced = false;
    let mut out = Vec::new();
    for line in raw.lines() {
        if !replaced && line.trim_start().starts_with("version:") {
            out.push(format!("version: {}+{next_build}", next.format()));
            replaced = true;
        } else {
            out.push(line.to_owned());
        }
    }
    if !replaced {
        return Err(String::from("更新 mobile/pubspec.yaml 版本失败"));
    }
    let mut content = out.join("\n");
    if raw.ends_with('\n') {
        content.push('\n');
    }
    fs::write(&path, content).map_err(|e| format!("写入 mobile/pubspec.yaml 失败：{e}"))
}

fn render_release_section(version: Semver, date: &str, items: &[Changeset]) -> String {
    let mut out = String::new();
    out.push_str(&format!("## {} ({date})\n", version.format()));

    let mut highlights: Vec<&Changeset> = items.iter().filter(|c| c.highlight.is_some()).collect();
    highlights.sort_by_key(|c| c.highlight.unwrap_or(9));
    if !highlights.is_empty() {
        out.push_str("\n### 重点\n\n");
        for cs in highlights {
            let title = cs.title.as_deref().unwrap_or("");
            out.push_str(&format!("- **{title}**：{}\n", cs.text));
        }
    }

    let behaviors: Vec<&Changeset> = items.iter().filter(|c| c.behavior).collect();
    if !behaviors.is_empty() {
        out.push_str("\n### 用起来不一样的地方\n\n");
        for cs in behaviors {
            out.push_str(&format!("- `变更` {}\n", cs.text));
        }
    }

    for &(slug, heading) in AREAS {
        let mut group: Vec<&Changeset> = items
            .iter()
            .filter(|c| !c.behavior && c.area == slug)
            .collect();
        if group.is_empty() {
            continue;
        }
        group.sort_by_key(|c| match c.bump {
            Bump::Major => 0,
            Bump::Minor => 1,
            Bump::Patch => 2,
        });
        out.push_str(&format!("\n### {heading}\n\n"));
        for cs in group {
            out.push_str(&format!("- `{}` {}\n", cs.bump.badge(), cs.text));
        }
    }

    out
}

fn prepend_changelog(root: &Path, section: &str) -> Result<String, String> {
    let path = root.join("CHANGELOG.md");
    let existing = fs::read_to_string(&path).unwrap_or_else(|_| String::from(CHANGELOG_HEADER));
    let body_after_first_version = match existing.find("\n## ") {
        Some(pos) => existing.get(pos + 1..).unwrap_or(""),
        None => "",
    };
    let mut next = String::from(CHANGELOG_HEADER);
    next.push('\n');
    next.push_str(section.trim_end());
    next.push('\n');
    if !body_after_first_version.is_empty() {
        next.push('\n');
        next.push_str(body_after_first_version.trim_start());
        if !next.ends_with('\n') {
            next.push('\n');
        }
    }
    Ok(next)
}

fn extract_release_section(changelog: &str, version: &str) -> Option<String> {
    let target = format!("## {}", version.trim().trim_start_matches('v'));
    let mut collecting = false;
    let mut lines = Vec::new();
    for line in changelog.lines() {
        if !collecting {
            if line == target || line.starts_with(&format!("{target} ")) {
                collecting = true;
                lines.push(line);
            }
        } else if line.starts_with("## ") {
            break;
        } else {
            lines.push(line);
        }
    }
    if lines.is_empty() {
        return None;
    }
    Some(lines.join("\n").trim().to_owned())
}

fn cmd_change(root: &Path, args: &[String]) -> Result<(), String> {
    let Some(level_raw) = args.first() else {
        return Err(String::from(
            "用法：cargo xtask change <patch|minor|major> \"<说明>\" --area <模块> [--behavior] [--highlight 1..4 --title \"<标题>\"] [--issues 12,34]",
        ));
    };
    let Some(desc_raw) = args.get(1) else {
        return Err(String::from("缺少变更说明文本"));
    };
    let bump = Bump::parse(level_raw)?;
    let desc = validate_user_text(desc_raw, "变更说明")?;

    let mut area: Option<String> = None;
    let mut issues: Vec<u64> = Vec::new();
    let mut behavior = false;
    let mut highlight: Option<u8> = None;
    let mut title: Option<String> = None;

    let mut idx = 2_usize;
    while let Some(flag) = args.get(idx) {
        match flag.as_str() {
            "--area" => {
                let val = args
                    .get(idx + 1)
                    .ok_or_else(|| String::from("--area 缺少值"))?;
                if area_title(val).is_none() {
                    return Err(format!("未知 area：{val}"));
                }
                area = Some(val.clone());
                idx += 2;
            }
            "--issues" => {
                let val = args
                    .get(idx + 1)
                    .ok_or_else(|| String::from("--issues 缺少值"))?;
                issues = parse_issues_csv(val)?;
                idx += 2;
            }
            "--behavior" => {
                behavior = true;
                idx += 1;
            }
            "--highlight" => {
                let val = args
                    .get(idx + 1)
                    .ok_or_else(|| String::from("--highlight 缺少值"))?;
                let n = val
                    .parse::<u8>()
                    .map_err(|_| format!("highlight 必须为 1..4：{val}"))?;
                if !(1..=4).contains(&n) {
                    return Err(String::from("highlight 必须为 1..4"));
                }
                highlight = Some(n);
                idx += 2;
            }
            "--title" => {
                let val = args
                    .get(idx + 1)
                    .ok_or_else(|| String::from("--title 缺少值"))?;
                title = Some(val.trim().to_owned());
                idx += 2;
            }
            other => return Err(format!("未知参数：{other}")),
        }
    }

    let area = area.ok_or_else(|| String::from("必须通过 --area 指定模块分区"))?;
    if highlight.is_some() && title.as_deref().unwrap_or("").is_empty() {
        return Err(String::from("使用 --highlight 时必须同时传入 --title"));
    }

    let dir = root.join(".changeset");
    fs::create_dir_all(&dir).map_err(|e| format!("创建 .changeset 目录失败：{e}"))?;
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let file_path = dir.join(format!("{}-{area}-{stamp}.md", bump.as_str()));

    let mut content = format!("---\ndefault: {}\narea: {area}\n", bump.as_str());
    if !issues.is_empty() {
        let joined = issues
            .iter()
            .map(u64::to_string)
            .collect::<Vec<_>>()
            .join(", ");
        content.push_str(&format!("issues: [{joined}]\n"));
    }
    if behavior {
        content.push_str("behavior: true\n");
    }
    if let Some(h) = highlight {
        content.push_str(&format!("highlight: {h}\n"));
    }
    content.push_str("---\n");
    if let Some(t) = title {
        content.push_str(&format!("# {t}\n"));
    }
    content.push_str(&desc);
    content.push('\n');

    fs::write(&file_path, content).map_err(|e| format!("写入变更集失败：{e}"))?;
    println!("已创建变更集：{}", file_path.display());
    Ok(())
}

fn cmd_status(root: &Path) -> Result<(), String> {
    let cur = read_cargo_version(root)?;
    let items = load_changesets(root)?;
    if items.is_empty() {
        println!("当前版本：{}，暂无待发布变更集。", cur.format());
        return Ok(());
    }
    let max_bump = items.iter().map(|c| c.bump).max().unwrap_or(Bump::Patch);
    let next = cur.bump(max_bump);
    println!(
        "当前版本：{}，待发布变更集：{} 条，预计下一版本：{}（{}）",
        cur.format(),
        items.len(),
        next.format(),
        max_bump.as_str()
    );
    for cs in &items {
        let tag = if cs.behavior {
            "变更"
        } else {
            cs.bump.badge()
        };
        let issue_note = if cs.issues.is_empty() {
            String::new()
        } else {
            format!(
                " (issues: {})",
                cs.issues
                    .iter()
                    .map(u64::to_string)
                    .collect::<Vec<_>>()
                    .join(",")
            )
        };
        println!("  [{tag}] [{}] {}{issue_note}", cs.area, cs.text);
    }
    Ok(())
}

fn cmd_version(root: &Path, args: &[String]) -> Result<(), String> {
    let mut dry_run = false;
    let mut override_ver: Option<Semver> = None;
    let mut idx = 0_usize;
    while let Some(arg) = args.get(idx) {
        match arg.as_str() {
            "--dry-run" => {
                dry_run = true;
                idx += 1;
            }
            "--version" => {
                let raw = args
                    .get(idx + 1)
                    .ok_or_else(|| String::from("--version 缺少值"))?;
                override_ver = Some(Semver::parse(raw)?);
                idx += 2;
            }
            other => return Err(format!("未知参数：{other}")),
        }
    }

    let cur = read_cargo_version(root)?;
    let (_, cur_build) = read_pubspec_version(root)?;
    let items = load_changesets(root)?;
    if items.is_empty() {
        return Err(String::from("没有待发布的变更集，请先运行 cargo xtask change 创建条目"));
    }
    let max_bump = items.iter().map(|c| c.bump).max().unwrap_or(Bump::Patch);
    let next = override_ver.unwrap_or_else(|| cur.bump(max_bump));
    let date = today_utc();
    let section = render_release_section(next, &date, &items);

    if dry_run {
        println!("--dry-run 预览（{} -> {}，build {} -> {}）：\n", cur.format(), next.format(), cur_build, cur_build.saturating_add(1));
        println!("{section}");
        return Ok(());
    }

    let updated_changelog = prepend_changelog(root, &section)?;
    let changelog_path = root.join("CHANGELOG.md");
    fs::write(&changelog_path, &updated_changelog)
        .map_err(|e| format!("写入 CHANGELOG.md 失败：{e}"))?;

    let asset_dir = root.join("mobile/assets/changelog");
    fs::create_dir_all(&asset_dir).map_err(|e| format!("创建内置日志目录失败：{e}"))?;
    fs::write(asset_dir.join("CHANGELOG.md"), &updated_changelog)
        .map_err(|e| format!("同步 mobile/assets/changelog/CHANGELOG.md 失败：{e}"))?;

    replace_cargo_version(root, next)?;
    replace_pubspec_version(root, next, cur_build.saturating_add(1))?;

    for cs in &items {
        fs::remove_file(&cs.path)
            .map_err(|e| format!("删除已消费变更集失败（{}）：{e}", cs.path.display()))?;
    }

    println!(
        "已完成版本更新：{} -> {}（build {}），已消费 {} 条变更集并同步内置更新日志。",
        cur.format(),
        next.format(),
        cur_build.saturating_add(1),
        items.len()
    );
    println!("下一步：在 backend/ 下运行 `cargo check --workspace` 刷新 Cargo.lock。");
    Ok(())
}

fn cmd_notes(root: &Path, args: &[String]) -> Result<(), String> {
    let Some(raw) = args.first() else {
        return Err(String::from("用法：cargo xtask notes <tag-or-version>"));
    };
    let ver = Semver::parse(raw)?.format();
    let changelog = fs::read_to_string(root.join("CHANGELOG.md"))
        .map_err(|e| format!("读取 CHANGELOG.md 失败：{e}"))?;
    let Some(section) = extract_release_section(&changelog, &ver) else {
        return Err(format!("CHANGELOG.md 中未找到版本 {ver} 的更新日志"));
    };
    println!("{section}");
    Ok(())
}

fn cmd_verify_tag(root: &Path, args: &[String]) -> Result<(), String> {
    let Some(raw_tag) = args.first() else {
        return Err(String::from("用法：cargo xtask verify-tag <tag>"));
    };
    let tag_ver = Semver::parse(raw_tag)?;
    let cargo_ver = read_cargo_version(root)?;
    let (pubspec_ver, _) = read_pubspec_version(root)?;

    if tag_ver != cargo_ver {
        return Err(format!(
            "标签版本（v{}）与 backend/Cargo.toml（{}）不一致",
            tag_ver.format(),
            cargo_ver.format()
        ));
    }
    if tag_ver != pubspec_ver {
        return Err(format!(
            "标签版本（v{}）与 mobile/pubspec.yaml（{}）不一致",
            tag_ver.format(),
            pubspec_ver.format()
        ));
    }
    let _pending = load_changesets(root)?;
    let changelog = fs::read_to_string(root.join("CHANGELOG.md"))
        .map_err(|e| format!("读取 CHANGELOG.md 失败：{e}"))?;
    if extract_release_section(&changelog, &tag_ver.format()).is_none() {
        return Err(format!(
            "CHANGELOG.md 中缺少版本 {} 的发布说明",
            tag_ver.format()
        ));
    }
    let bundled = fs::read_to_string(root.join("mobile/assets/changelog/CHANGELOG.md"))
        .map_err(|e| format!("读取内置 mobile/assets/changelog/CHANGELOG.md 失败：{e}"))?;
    if changelog != bundled {
        return Err(String::from(
            "CHANGELOG.md 与 mobile/assets/changelog/CHANGELOG.md 内容不一致，请重新运行 cargo xtask version 同步",
        ));
    }
    println!("版本校验通过：v{}（Cargo.toml / pubspec.yaml / CHANGELOG.md 一致）", tag_ver.format());
    Ok(())
}

fn run() -> Result<(), String> {
    let root = repo_root()?;
    let args: Vec<String> = env::args().skip(1).collect();
    let Some(cmd) = args.first() else {
        return Err(String::from(
            "用法：cargo xtask <change|status|version|notes|verify-tag>",
        ));
    };
    let rest = args.get(1..).unwrap_or(&[]);
    match cmd.as_str() {
        "change" => cmd_change(&root, rest),
        "status" => cmd_status(&root),
        "version" => cmd_version(&root, rest),
        "notes" => cmd_notes(&root, rest),
        "verify-tag" => cmd_verify_tag(&root, rest),
        other => Err(format!("未知子命令：{other}")),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("xtask 错误：{err}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semver_and_validation_rules() -> Result<(), String> {
        let v = Semver::parse("v2.0.13+83")?;
        assert_eq!(v.bump(Bump::Patch).format(), "2.0.14");
        assert_eq!(v.bump(Bump::Minor).format(), "2.1.0");
        assert_eq!(v.bump(Bump::Major).format(), "3.0.0");

        assert!(validate_user_text("支持自动检查更新", "t").is_ok());
        assert!(validate_user_text("修复 #42 问题", "t").is_err());
        assert!(validate_user_text("第一句。第二句。", "t").is_err());
        Ok(())
    }

    #[test]
    fn render_and_extract_changelog_section() -> Result<(), String> {
        let items = vec![
            Changeset {
                path: PathBuf::from("a.md"),
                bump: Bump::Minor,
                area: String::from("updates"),
                issues: vec![12],
                behavior: false,
                highlight: Some(1),
                title: Some(String::from("历史日志")),
                text: String::from("设置页可查看历史版本更新日志"),
            },
            Changeset {
                path: PathBuf::from("b.md"),
                bump: Bump::Patch,
                area: String::from("usage"),
                issues: Vec::new(),
                behavior: true,
                highlight: None,
                title: None,
                text: String::from("默认开启启动自动检查更新"),
            },
        ];
        let rendered = render_release_section(Semver::parse("2.1.0")?, "2026-12-31", &items);
        assert!(rendered.contains("### 重点"));
        assert!(rendered.contains("### 用起来不一样的地方"));
        assert!(rendered.contains("### 设置与更新"));
        let extracted = extract_release_section(&format!("{CHANGELOG_HEADER}\n{rendered}"), "v2.1.0")
            .ok_or_else(|| String::from("extract failed"))?;
        assert!(extracted.starts_with("## 2.1.0 (2026-12-31)"));
        Ok(())
    }
}
