//! 万能技能来源解析器（`owner/repo`、`npx skills add`、GitHub/GitLab/Gitee、`skills.sh`/`ClawHub`、本地归档）与 SSRF 防护。

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::OnceLock;

use core_types::skill::{SkillOrigin, SkillSourceKind};
use regex::Regex;
use serde::{Deserialize, Serialize};
use url::Url;

use crate::hash::{has_windows_drive_prefix, sanitize_archive_rel_path};
use crate::SkillError;

pub const MARKET_SKILLS_SH: &str = "skills.sh";
pub const MARKET_CLAWHUB: &str = "clawhub";

/// 万能来源解析输出结构。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedSource {
    pub kind: SkillSourceKind,
    pub raw_input: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subpath: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill_selector: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skill_selectors: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub market_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_path: Option<String>,
    #[serde(default)]
    pub is_local: bool,
    #[serde(default)]
    pub is_archive: bool,
    #[serde(default)]
    pub is_ssh: bool,
    #[serde(default)]
    pub from_npx_command: bool,
}

impl ParsedSource {
    /// 转换为可持久化的 `SkillOrigin`。
    pub fn to_skill_origin(&self) -> SkillOrigin {
        let sub = self
            .subpath
            .clone()
            .or_else(|| self.skill_selector.clone());
        SkillOrigin {
            kind: self.kind,
            source_id: None,
            raw_input: Some(self.raw_input.clone()),
            repo_url: self.repo_url.clone(),
            owner: self.owner.clone(),
            repo: self.repo.clone(),
            git_ref: self.git_ref.clone(),
            commit_sha: None,
            subpath: sub,
            market_name: self.market_name.clone(),
            market_slug: self.skill_selector.clone(),
            fetcher_machine_id: None,
        }
    }
}

struct SourceRegexes {
    owner_repo_seg: Option<Regex>,
    scp_git_url: Option<Regex>,
    scheme_prefix: Option<Regex>,
}

static SOURCE_REGEXES: OnceLock<SourceRegexes> = OnceLock::new();

fn source_regexes() -> &'static SourceRegexes {
    SOURCE_REGEXES.get_or_init(|| SourceRegexes {
        owner_repo_seg: Regex::new(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$").ok(),
        scp_git_url: Regex::new(r"^([A-Za-z0-9._-]+)@([A-Za-z0-9.-]+):([^\s]+)$").ok(),
        scheme_prefix: Regex::new(r"^([A-Za-z][A-Za-z0-9+.-]*):").ok(),
    })
}

/// 解析万能来源输入，支持 `npx skills add`、GitHub 速记、GitHub/GitLab/Gitee URL、
/// `skills.sh` / `ClawHub` 市场链接、SSH Git 与本地路径/归档，并硬阻断危险协议与参数注入。
pub fn parse_source_input(raw: &str) -> Result<ParsedSource, SkillError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(SkillError::InvalidSpec("技能来源输入为空".to_owned()));
    }
    if has_control_chars(trimmed) {
        return Err(SkillError::InvalidSpec(
            "来源输入不允许包含控制字符".to_owned(),
        ));
    }
    if looks_like_npx_skills_command(trimmed) {
        return parse_npx_skills_command(trimmed);
    }
    parse_single_source_target(trimmed, trimmed)
}

fn parse_single_source_target(target: &str, raw_original: &str) -> Result<ParsedSource, SkillError> {
    let target = target.trim();
    if target.is_empty() {
        return Err(SkillError::InvalidSpec("技能来源目标为空".to_owned()));
    }
    if has_control_chars(target) {
        return Err(SkillError::InvalidSpec(
            "来源目标不允许包含控制字符".to_owned(),
        ));
    }

    let lower = target.to_ascii_lowercase();
    if lower.starts_with("ext::")
        || lower.starts_with("git::")
        || lower.starts_with("fd::")
        || lower.starts_with("file:")
        || lower.starts_with("gopher:")
        || lower.starts_with("javascript:")
    {
        return Err(SkillError::InvalidSpec(format!(
            "被安全策略禁用的来源协议: {target:?}"
        )));
    }

    if is_windows_drive_path(target) || is_explicit_local_path(target) {
        return Ok(build_local_source(target, raw_original));
    }

    let res = source_regexes();
    if res
        .scheme_prefix
        .as_ref()
        .is_some_and(|re| re.is_match(target))
    {
        let before_colon = target.split_once(':').map_or("", |(head, _)| head);
        if !before_colon.contains('@') {
            return parse_url_source(target, raw_original);
        }
    }

    if let Some(caps) = res.scp_git_url.as_ref().and_then(|re| re.captures(target)) {
        let user = caps.get(1).map_or("", |m| m.as_str());
        let host = caps.get(2).map_or("", |m| m.as_str());
        let repo_path = caps.get(3).map_or("", |m| m.as_str());
        return parse_scp_git_source(user, host, repo_path, raw_original);
    }

    if is_archive_filename(target) {
        return Ok(build_local_source(target, raw_original));
    }

    if target.starts_with('-') {
        return Err(SkillError::InvalidSpec(
            "来源目标禁止以 '-' 开头（防范 Git 选项注入）".to_owned(),
        ));
    }

    parse_github_shorthand(target, raw_original)
}

fn looks_like_npx_skills_command(input: &str) -> bool {
    let Ok(fields) = split_shell_args(input) else {
        return false;
    };
    if fields.len() < 3 {
        return false;
    }
    let first = fields.first().map_or("", String::as_str).to_ascii_lowercase();
    let second = fields.get(1).map_or("", String::as_str).to_ascii_lowercase();
    match first.as_str() {
        "npx" | "pnpx" | "bunx" => true,
        "yarn" | "pnpm" => fields.len() >= 4 && second == "dlx",
        "skills" => second == "add" || second == "install",
        _ => false,
    }
}

fn parse_npx_skills_command(raw: &str) -> Result<ParsedSource, SkillError> {
    let args = split_shell_args(raw)?;
    let first = args.first().map_or("", String::as_str).to_ascii_lowercase();
    let mut i: usize = match first.as_str() {
        "npx" | "pnpx" | "bunx" => 1,
        "yarn" | "pnpm" => {
            if !matches!(args.get(1), Some(s) if s.eq_ignore_ascii_case("dlx")) {
                return Err(SkillError::InvalidSpec(
                    "预期 dlx 子命令".to_owned(),
                ));
            }
            2
        }
        "skills" => 0,
        _ => {
            return Err(SkillError::InvalidSpec(format!(
                "不支持的包执行器: {first:?}"
            )));
        }
    };

    while let Some(flag) = args.get(i) {
        if !flag.starts_with('-') {
            break;
        }
        if flag == "-p" || flag == "--package" {
            i = i.saturating_add(2);
        } else {
            i = i.saturating_add(1);
        }
    }

    let pkg = args
        .get(i)
        .ok_or_else(|| SkillError::InvalidSpec("缺少 skills CLI 包名".to_owned()))?
        .to_ascii_lowercase();
    if pkg != "skills"
        && !pkg.starts_with("skills@")
        && pkg != "vercel-labs/skills"
        && !pkg.starts_with("vercel-labs/skills@")
    {
        return Err(SkillError::InvalidSpec(format!(
            "仅支持 skills CLI 命令，收到包名: {pkg:?}"
        )));
    }
    i += 1;

    let subcmd = args
        .get(i)
        .ok_or_else(|| SkillError::InvalidSpec("缺少 add/install 子命令".to_owned()))?
        .to_ascii_lowercase();
    if !matches!(subcmd.as_str(), "add" | "install" | "i") {
        return Err(SkillError::InvalidSpec(format!(
            "预期 add/install 子命令，收到: {subcmd:?}"
        )));
    }
    i += 1;

    let mut target: Option<String> = None;
    let mut skill_selectors: Vec<String> = Vec::new();
    let mut ref_override: Option<String> = None;
    let mut path_override: Option<String> = None;

    while let Some(tok) = args.get(i) {
        if tok == "--skill" || tok == "-s" {
            i += 1;
            let val = args
                .get(i)
                .ok_or_else(|| SkillError::InvalidSpec(format!("{tok} 缺少参数值")))?;
            skill_selectors.push(val.clone());
        } else if let Some(val) = tok.strip_prefix("--skill=") {
            skill_selectors.push(val.to_owned());
        } else if tok == "--ref" || tok == "--branch" || tok == "-b" {
            i += 1;
            let val = args
                .get(i)
                .ok_or_else(|| SkillError::InvalidSpec(format!("{tok} 缺少参数值")))?;
            ref_override = Some(val.clone());
        } else if let Some(val) = tok.strip_prefix("--ref=") {
            ref_override = Some(val.to_owned());
        } else if let Some(val) = tok.strip_prefix("--branch=") {
            ref_override = Some(val.to_owned());
        } else if tok == "--path" || tok == "--subpath" {
            i += 1;
            let val = args
                .get(i)
                .ok_or_else(|| SkillError::InvalidSpec(format!("{tok} 缺少参数值")))?;
            path_override = Some(val.clone());
        } else if let Some(val) = tok.strip_prefix("--path=") {
            path_override = Some(val.to_owned());
        } else if let Some(val) = tok.strip_prefix("--subpath=") {
            path_override = Some(val.to_owned());
        } else if tok == "-a" || tok == "--agent" || tok == "--agents" {
            if args.get(i + 1).is_some_and(|next| !next.starts_with('-')) {
                i += 1;
            }
        } else if tok.starts_with('-') {
            // 忽略 -g / --global / -y / --yes / --copy / --symlink / --all 等无害开关。
        } else if target.is_none() {
            target = Some(tok.clone());
        }
        i += 1;
    }

    let Some(target_str) = target else {
        return Err(SkillError::InvalidSpec(
            "skills add 命令缺少来源目标".to_owned(),
        ));
    };

    let mut parsed = parse_single_source_target(&target_str, raw)?;
    parsed.from_npx_command = true;

    if let Some(ref_val) = ref_override {
        validate_safe_git_ref(&ref_val)?;
        parsed.git_ref = Some(ref_val);
    }
    if let Some(path_val) = path_override {
        let clean_sub = validate_safe_subpath(&path_val)?;
        parsed.subpath = Some(clean_sub);
    }
    if !skill_selectors.is_empty() {
        for sel in &skill_selectors {
            validate_safe_selector(sel)?;
        }
        parsed.skill_selector = skill_selectors.first().cloned();
        parsed.skill_selectors = skill_selectors;
    }

    Ok(parsed)
}

fn parse_url_source(raw_url: &str, raw_original: &str) -> Result<ParsedSource, SkillError> {
    let u = Url::parse(raw_url)
        .map_err(|err| SkillError::InvalidSpec(format!("非法来源 URL: {err}")))?;
    let scheme = u.scheme().to_ascii_lowercase();
    if scheme != "https" && scheme != "http" {
        return Err(SkillError::InvalidSpec(format!(
            "不受支持的 URL 协议: {scheme:?}"
        )));
    }
    let host_raw = u
        .host_str()
        .ok_or_else(|| SkillError::InvalidSpec("URL 缺少主机名".to_owned()))?;
    let host = host_raw.to_ascii_lowercase();
    let authority = match u.port() {
        Some(port) => format!("{host_raw}:{port}"),
        None => host_raw.to_owned(),
    };

    let path_trimmed = u.path().trim_matches('/');
    let segs: Vec<&str> = path_trimmed.split('/').filter(|s| !s.is_empty()).collect();
    let frag_ref = u
        .fragment()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    if let Some(ref rf) = frag_ref {
        validate_safe_git_ref(rf)?;
    }

    // 1. skills.sh 市场链接
    if host == "skills.sh" || host == "www.skills.sh" {
        let Some(&owner) = segs.first() else {
            return Err(SkillError::InvalidSpec("非法 skills.sh URL".to_owned()));
        };
        let Some(&repo_raw) = segs.get(1) else {
            return Err(SkillError::InvalidSpec("非法 skills.sh URL".to_owned()));
        };
        let repo = repo_raw.strip_suffix(".git").unwrap_or(repo_raw);
        if !is_safe_owner_repo(owner) || !is_safe_owner_repo(repo) {
            return Err(SkillError::InvalidSpec(
                "skills.sh URL 包含非法 owner/repo".to_owned(),
            ));
        }
        let mut parsed = ParsedSource {
            kind: SkillSourceKind::Market,
            raw_input: raw_original.to_owned(),
            market_name: Some(MARKET_SKILLS_SH.to_owned()),
            owner: Some(owner.to_owned()),
            repo: Some(repo.to_owned()),
            repo_url: Some(format!("https://github.com/{owner}/{repo}.git")),
            ..ParsedSource::default()
        };
        if let Some(rest) = segs.get(2..) {
            if !rest.is_empty() {
                let sel = rest.join("/");
                validate_safe_selector(&sel)?;
                parsed.skill_selector = Some(sel.clone());
                parsed.skill_selectors = vec![sel];
            }
        }
        return Ok(parsed);
    }

    // 2. ClawHub 市场链接
    if host == "clawhub.ai" || host == "www.clawhub.ai" {
        if segs.len() >= 3 && segs.first().is_some_and(|s| s.eq_ignore_ascii_case("skills-sh")) {
            let owner = segs.get(1).copied().unwrap_or("");
            let repo_raw = segs.get(2).copied().unwrap_or("");
            let repo = repo_raw.strip_suffix(".git").unwrap_or(repo_raw);
            if !is_safe_owner_repo(owner) || !is_safe_owner_repo(repo) {
                return Err(SkillError::InvalidSpec(
                    "ClawHub skills-sh 链接包含非法 owner/repo".to_owned(),
                ));
            }
            let mut parsed = ParsedSource {
                kind: SkillSourceKind::Market,
                raw_input: raw_original.to_owned(),
                market_name: Some(MARKET_SKILLS_SH.to_owned()),
                owner: Some(owner.to_owned()),
                repo: Some(repo.to_owned()),
                repo_url: Some(format!("https://github.com/{owner}/{repo}.git")),
                ..ParsedSource::default()
            };
            if let Some(rest) = segs.get(3..) {
                if !rest.is_empty() {
                    let sel = rest.join("/");
                    validate_safe_selector(&sel)?;
                    parsed.skill_selector = Some(sel.clone());
                    parsed.skill_selectors = vec![sel];
                }
            }
            return Ok(parsed);
        }
        if path_trimmed.eq_ignore_ascii_case("api/v1/download") {
            let mut slug = String::new();
            let mut owner = String::new();
            for (k, v) in u.query_pairs() {
                if k == "slug" && slug.is_empty() {
                    slug = v.trim().to_owned();
                } else if (k == "ownerHandle" || k == "owner") && owner.is_empty() {
                    owner = v.trim().to_owned();
                }
            }
            if slug.is_empty() {
                return Err(SkillError::InvalidSpec(
                    "ClawHub 下载链接缺少 slug 参数".to_owned(),
                ));
            }
            validate_safe_selector(&slug)?;
            if !owner.is_empty() && !is_safe_owner_repo(&owner) {
                return Err(SkillError::InvalidSpec(
                    "ClawHub 下载链接包含非法 owner".to_owned(),
                ));
            }
            let download_url = build_clawhub_download_url(&owner, &slug);
            return Ok(ParsedSource {
                kind: SkillSourceKind::Market,
                raw_input: raw_original.to_owned(),
                market_name: Some(MARKET_CLAWHUB.to_owned()),
                owner: (!owner.is_empty()).then_some(owner),
                skill_selector: Some(slug.clone()),
                skill_selectors: vec![slug],
                is_archive: true,
                repo_url: Some(download_url),
                ..ParsedSource::default()
            });
        }
        let (owner, slug) = match segs.as_slice() {
            [o, mid, s] if mid.eq_ignore_ascii_case("skills") => ((*o).to_owned(), (*s).to_owned()),
            [first, s] if first.eq_ignore_ascii_case("skills") => (String::new(), (*s).to_owned()),
            [o, s] => ((*o).to_owned(), (*s).to_owned()),
            _ => {
                return Err(SkillError::InvalidSpec("非法 clawhub.ai URL".to_owned()));
            }
        };
        if !owner.is_empty() && !is_safe_owner_repo(&owner) {
            return Err(SkillError::InvalidSpec(
                "clawhub.ai URL 包含非法 owner".to_owned(),
            ));
        }
        validate_safe_selector(&slug)?;
        let download_url = build_clawhub_download_url(&owner, &slug);
        return Ok(ParsedSource {
            kind: SkillSourceKind::Market,
            raw_input: raw_original.to_owned(),
            market_name: Some(MARKET_CLAWHUB.to_owned()),
            owner: (!owner.is_empty()).then_some(owner),
            skill_selector: Some(slug.clone()),
            skill_selectors: vec![slug],
            is_archive: true,
            repo_url: Some(download_url),
            ..ParsedSource::default()
        });
    }

    // 3. 直链压缩归档 URL（含 GitHub archive/releases `.tar.gz`/`.zip`）
    if is_archive_filename(u.path()) {
        let mut clean = u.clone();
        clean.set_fragment(None);
        return Ok(ParsedSource {
            kind: SkillSourceKind::Archive,
            raw_input: raw_original.to_owned(),
            repo_url: Some(clean.to_string()),
            is_archive: true,
            ..ParsedSource::default()
        });
    }

    // 4. GitHub URL
    if host == "github.com" || host == "www.github.com" {
        let Some(&owner) = segs.first() else {
            return Err(SkillError::InvalidSpec(
                "GitHub URL 必须包含 owner/repo".to_owned(),
            ));
        };
        let Some(&repo_raw) = segs.get(1) else {
            return Err(SkillError::InvalidSpec(
                "GitHub URL 必须包含 owner/repo".to_owned(),
            ));
        };
        let repo = repo_raw.strip_suffix(".git").unwrap_or(repo_raw);
        if !is_safe_owner_repo(owner) || !is_safe_owner_repo(repo) {
            return Err(SkillError::InvalidSpec(
                "GitHub URL 包含非法 owner/repo".to_owned(),
            ));
        }
        let mut parsed = ParsedSource {
            kind: SkillSourceKind::Github,
            raw_input: raw_original.to_owned(),
            owner: Some(owner.to_owned()),
            repo: Some(repo.to_owned()),
            repo_url: Some(format!("https://github.com/{owner}/{repo}.git")),
            git_ref: frag_ref,
            ..ParsedSource::default()
        };
        if let (Some(&mode), Some(&ref_seg)) = (segs.get(2), segs.get(3)) {
            if mode == "tree" || mode == "blob" {
                validate_safe_git_ref(ref_seg)?;
                parsed.git_ref = Some(ref_seg.to_owned());
                if let Some(sub_slice) = segs.get(4..) {
                    let mut sub_segs: Vec<&str> = sub_slice.to_vec();
                    if mode == "blob"
                        && sub_segs
                            .last()
                            .is_some_and(|s| s.eq_ignore_ascii_case("SKILL.md"))
                    {
                        let _ = sub_segs.pop();
                    }
                    if !sub_segs.is_empty() {
                        parsed.subpath = Some(validate_safe_subpath(&sub_segs.join("/"))?);
                    }
                }
            }
        }
        return Ok(parsed);
    }

    // 5. Gitee URL
    if host == "gitee.com" || host == "www.gitee.com" {
        let Some(&owner) = segs.first() else {
            return Err(SkillError::InvalidSpec(
                "Gitee URL 必须包含 owner/repo".to_owned(),
            ));
        };
        let Some(&repo_raw) = segs.get(1) else {
            return Err(SkillError::InvalidSpec(
                "Gitee URL 必须包含 owner/repo".to_owned(),
            ));
        };
        let repo = repo_raw.strip_suffix(".git").unwrap_or(repo_raw);
        let mut parsed = ParsedSource {
            kind: SkillSourceKind::Git,
            raw_input: raw_original.to_owned(),
            owner: Some(owner.to_owned()),
            repo: Some(repo.to_owned()),
            repo_url: Some(format!("{scheme}://{authority}/{owner}/{repo}.git")),
            git_ref: frag_ref,
            ..ParsedSource::default()
        };
        if let (Some(&mode), Some(&ref_seg)) = (segs.get(2), segs.get(3)) {
            if mode == "tree" || mode == "blob" {
                validate_safe_git_ref(ref_seg)?;
                parsed.git_ref = Some(ref_seg.to_owned());
                if let Some(sub_slice) = segs.get(4..) {
                    let mut sub_segs: Vec<&str> = sub_slice.to_vec();
                    if mode == "blob"
                        && sub_segs
                            .last()
                            .is_some_and(|s| s.eq_ignore_ascii_case("SKILL.md"))
                    {
                        let _ = sub_segs.pop();
                    }
                    if !sub_segs.is_empty() {
                        parsed.subpath = Some(validate_safe_subpath(&sub_segs.join("/"))?);
                    }
                }
            }
        }
        return Ok(parsed);
    }

    // 6. GitLab 风格 `/-/tree/<ref>/<subpath>` 或 `/-/blob/<ref>/<subpath>/SKILL.md`
    if let Some(dash_idx) = segs.iter().position(|&s| s == "-") {
        if dash_idx >= 2 {
            if let (Some(&mode), Some(&ref_seg)) = (segs.get(dash_idx + 1), segs.get(dash_idx + 2))
            {
                if mode == "tree" || mode == "blob" {
                    validate_safe_git_ref(ref_seg)?;
                    let repo_segs = segs.get(..dash_idx).unwrap_or(&[]);
                    let owner = repo_segs
                        .get(..repo_segs.len().saturating_sub(1))
                        .map_or_else(String::new, |s| s.join("/"));
                    let repo_raw = repo_segs.last().copied().unwrap_or("");
                    let repo = repo_raw.strip_suffix(".git").unwrap_or(repo_raw);
                    let repo_path_joined = repo_segs.join("/");
                    let repo_path = repo_path_joined
                        .strip_suffix(".git")
                        .unwrap_or(&repo_path_joined);
                    let mut parsed = ParsedSource {
                        kind: SkillSourceKind::Git,
                        raw_input: raw_original.to_owned(),
                        owner: (!owner.is_empty()).then_some(owner),
                        repo: Some(repo.to_owned()),
                        repo_url: Some(format!("{scheme}://{authority}/{repo_path}.git")),
                        git_ref: Some(ref_seg.to_owned()),
                        ..ParsedSource::default()
                    };
                    if let Some(sub_slice) = segs.get(dash_idx + 3..) {
                        let mut sub_segs: Vec<&str> = sub_slice.to_vec();
                        if mode == "blob"
                            && sub_segs
                                .last()
                                .is_some_and(|s| s.eq_ignore_ascii_case("SKILL.md"))
                        {
                            let _ = sub_segs.pop();
                        }
                        if !sub_segs.is_empty() {
                            parsed.subpath = Some(validate_safe_subpath(&sub_segs.join("/"))?);
                        }
                    }
                    return Ok(parsed);
                }
            }
        }
    }

    // 7. 通用 Git HTTP(S) URL
    if segs.is_empty() {
        return Err(SkillError::InvalidSpec("URL 缺少仓库路径".to_owned()));
    }
    let mut clean = u.clone();
    clean.set_fragment(None);
    let last_seg = segs.last().copied().unwrap_or("");
    let repo_name = last_seg.strip_suffix(".git").unwrap_or(last_seg).to_owned();
    let owner_name = if segs.len() >= 2 {
        segs.get(..segs.len() - 1).map(|s| s.join("/"))
    } else {
        None
    };
    Ok(ParsedSource {
        kind: SkillSourceKind::Git,
        raw_input: raw_original.to_owned(),
        owner: owner_name,
        repo: Some(repo_name),
        repo_url: Some(clean.to_string()),
        git_ref: frag_ref,
        ..ParsedSource::default()
    })
}

fn parse_scp_git_source(
    user: &str,
    host: &str,
    repo_path: &str,
    raw_original: &str,
) -> Result<ParsedSource, SkillError> {
    if host.starts_with('-') || repo_path.starts_with('-') || repo_path.contains("..") {
        return Err(SkillError::InvalidSpec("不安全的 SSH Git 路径".to_owned()));
    }
    let trimmed_path = repo_path.trim_matches('/');
    let segs: Vec<&str> = trimmed_path.split('/').filter(|s| !s.is_empty()).collect();
    if segs.len() < 2 {
        return Err(SkillError::InvalidSpec("非法 SSH Git 仓库路径".to_owned()));
    }
    let kind = if host.eq_ignore_ascii_case("github.com") {
        SkillSourceKind::Github
    } else {
        SkillSourceKind::Git
    };
    let owner = segs
        .get(..segs.len() - 1)
        .map_or_else(String::new, |s| s.join("/"));
    let repo_raw = segs.last().copied().unwrap_or("");
    let repo = repo_raw.strip_suffix(".git").unwrap_or(repo_raw);
    Ok(ParsedSource {
        kind,
        raw_input: raw_original.to_owned(),
        owner: Some(owner),
        repo: Some(repo.to_owned()),
        repo_url: Some(format!("{user}@{host}:{trimmed_path}")),
        is_ssh: true,
        ..ParsedSource::default()
    })
}

fn parse_github_shorthand(target: &str, raw_original: &str) -> Result<ParsedSource, SkillError> {
    let mut work = target;
    let mut git_ref: Option<String> = None;
    if let Some((base, frag)) = work.split_once('#') {
        work = base;
        let trimmed_ref = frag.trim();
        if trimmed_ref.is_empty() {
            return Err(SkillError::InvalidSpec("'#' 后缺少 ref 名称".to_owned()));
        }
        validate_safe_git_ref(trimmed_ref)?;
        git_ref = Some(trimmed_ref.to_owned());
    }

    let mut skill_sel: Option<String> = None;
    if let Some((base, sel)) = work.split_once('@') {
        work = base;
        let trimmed_sel = sel.trim();
        if trimmed_sel.is_empty() {
            return Err(SkillError::InvalidSpec("'@' 后缺少技能选择器".to_owned()));
        }
        validate_safe_selector(trimmed_sel)?;
        skill_sel = Some(trimmed_sel.to_owned());
    }

    let segs: Vec<&str> = work.split('/').filter(|s| !s.is_empty()).collect();
    let Some(&owner) = segs.first() else {
        return Err(SkillError::InvalidSpec(
            "预期 owner/repo、URL、npx skills add 或本地路径".to_owned(),
        ));
    };
    let Some(&repo_raw) = segs.get(1) else {
        return Err(SkillError::InvalidSpec(
            "预期 owner/repo、URL、npx skills add 或本地路径".to_owned(),
        ));
    };
    let repo = repo_raw.strip_suffix(".git").unwrap_or(repo_raw);
    if !is_safe_owner_repo(owner) || !is_safe_owner_repo(repo) {
        return Err(SkillError::InvalidSpec(format!(
            "非法的 owner/repo 标识: {target:?}"
        )));
    }

    let mut parsed = ParsedSource {
        kind: SkillSourceKind::Github,
        raw_input: raw_original.to_owned(),
        owner: Some(owner.to_owned()),
        repo: Some(repo.to_owned()),
        repo_url: Some(format!("https://github.com/{owner}/{repo}.git")),
        git_ref,
        ..ParsedSource::default()
    };

    if let Some(sub_segs) = segs.get(2..) {
        if !sub_segs.is_empty() {
            parsed.subpath = Some(validate_safe_subpath(&sub_segs.join("/"))?);
        }
    }
    if let Some(sel) = skill_sel {
        parsed.skill_selector = Some(sel.clone());
        parsed.skill_selectors = vec![sel];
    }
    Ok(parsed)
}

fn build_local_source(path_str: &str, raw_original: &str) -> ParsedSource {
    let is_arch = is_archive_filename(path_str);
    ParsedSource {
        kind: if is_arch {
            SkillSourceKind::Archive
        } else {
            SkillSourceKind::Local
        },
        raw_input: raw_original.to_owned(),
        local_path: Some(path_str.to_owned()),
        is_local: true,
        is_archive: is_arch,
        ..ParsedSource::default()
    }
}

/// 构造 ClawHub 官方 zip 下载接口地址。
pub fn build_clawhub_download_url(owner: &str, slug: &str) -> String {
    let mut url = match Url::parse("https://clawhub.ai/api/v1/download") {
        Ok(u) => u,
        Err(_) => return format!("https://clawhub.ai/api/v1/download?slug={}", slug.trim()),
    };
    {
        let mut pairs = url.query_pairs_mut();
        pairs.append_pair("slug", slug.trim());
        let trimmed_owner = owner.trim();
        if !trimmed_owner.is_empty() {
            pairs.append_pair("ownerHandle", trimmed_owner);
        }
    }
    url.to_string()
}

/// 判断主机名或 IP 字面量是否为云厂商元数据端点（任何场景下无条件永久阻断）。
pub fn is_cloud_metadata_host(host: &str) -> bool {
    let clean = host
        .trim()
        .trim_matches(|c| c == '[' || c == ']')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    if matches!(
        clean.as_str(),
        "169.254.169.254"
            | "169.254.170.2"
            | "100.100.100.200"
            | "metadata.google.internal"
            | "metadata.goog"
            | "instance-data"
            | "fd00:ec2::254"
    ) {
        return true;
    }
    if let Ok(ip) = clean.parse::<IpAddr>() {
        return is_cloud_metadata_ip(ip);
    }
    false
}

/// 判断解析后的 IP 是否为云元数据端点（包括 IPv4-mapped IPv6 映射地址）。
pub fn is_cloud_metadata_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            v4 == Ipv4Addr::new(169, 254, 169, 254)
                || v4 == Ipv4Addr::new(169, 254, 170, 2)
                || v4 == Ipv4Addr::new(100, 100, 100, 200)
        }
        IpAddr::V6(v6) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                return is_cloud_metadata_ip(IpAddr::V4(mapped));
            }
            v6 == Ipv6Addr::new(0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254)
        }
    }
}

/// 判断 IP 是否属于回环、内网私有网段、链路本地、CGNAT、ULA 或保留地址。
pub fn is_private_or_special_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [o0, o1, _, _] = v4.octets();
            let is_cgnat = o0 == 100 && (64..=127).contains(&o1);
            let is_this_net = o0 == 0;
            v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_multicast()
                || v4.is_broadcast()
                || v4.is_unspecified()
                || v4.is_documentation()
                || is_cgnat
                || is_this_net
        }
        IpAddr::V6(v6) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                return is_private_or_special_ip(IpAddr::V4(mapped));
            }
            let [seg0, ..] = v6.segments();
            let is_ula = (seg0 & 0xfe00) == 0xfc00;
            let is_link_local = (seg0 & 0xffc0) == 0xfe80;
            v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || is_ula
                || is_link_local
        }
    }
}

/// 校验单个已解析 IP 是否允许连接（云元数据 IP 无条件阻断；公网策略额外阻断内网/回环/链路本地/CGNAT）。
pub fn validate_resolved_ip(ip: IpAddr, allow_private_net: bool) -> Result<(), SkillError> {
    if is_cloud_metadata_ip(ip) {
        return Err(SkillError::InvalidSpec(format!(
            "SSRF 策略永久阻断云元数据端点 IP: {ip}"
        )));
    }
    if !allow_private_net && is_private_or_special_ip(ip) {
        return Err(SkillError::InvalidSpec(format!(
            "SSRF 策略阻断内网或回环 IP: {ip}"
        )));
    }
    Ok(())
}

/// 校验远端 HTTP/HTTPS 拉取 URL（字面主机名与 IP 阶段）。
pub fn validate_remote_fetch_url(
    raw_url: &str,
    allow_private_net: bool,
) -> Result<(), SkillError> {
    let trimmed = raw_url.trim();
    if trimmed.is_empty() {
        return Err(SkillError::InvalidSpec("远端拉取 URL 为空".to_owned()));
    }
    if has_control_chars(trimmed) || trimmed.starts_with('-') {
        return Err(SkillError::InvalidSpec(
            "远端拉取 URL 包含控制字符或非法前导 '-'".to_owned(),
        ));
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("file:")
        || lower.starts_with("ext::")
        || lower.starts_with("git::")
        || lower.starts_with("fd::")
    {
        return Err(SkillError::InvalidSpec(format!(
            "被安全策略禁用的远端协议: {trimmed:?}"
        )));
    }

    let u = Url::parse(trimmed)
        .map_err(|err| SkillError::InvalidSpec(format!("非法远端 URL: {err}")))?;
    let scheme = u.scheme().to_ascii_lowercase();
    if scheme != "https" && scheme != "http" {
        return Err(SkillError::InvalidSpec(format!(
            "远端拉取仅允许 http/https，收到: {scheme:?}"
        )));
    }
    let host_raw = u
        .host_str()
        .ok_or_else(|| SkillError::InvalidSpec("远端 URL 缺少主机名".to_owned()))?;
    let host = host_raw
        .trim_matches(|c| c == '[' || c == ']')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    if host.is_empty() {
        return Err(SkillError::InvalidSpec("远端 URL 主机名为空".to_owned()));
    }

    // 无论是否开启 allow_private_net，云元数据端点一律永久阻断。
    if is_cloud_metadata_host(&host) {
        return Err(SkillError::InvalidSpec(format!(
            "SSRF 策略永久阻断云元数据主机: {host}"
        )));
    }

    if !allow_private_net {
        if host == "localhost"
            || host.ends_with(".localhost")
            || host.ends_with(".local")
            || host.ends_with(".internal")
        {
            return Err(SkillError::InvalidSpec(format!(
                "SSRF 策略阻断本机或内网域名: {host}"
            )));
        }
        if let Ok(ip) = host.parse::<IpAddr>() {
            validate_resolved_ip(ip, false)?;
        }
    }

    Ok(())
}

/// 校验解析后的来源是否允许发起远端拉取。
pub fn validate_remote_source(
    parsed: &ParsedSource,
    allow_private_net: bool,
) -> Result<(), SkillError> {
    if parsed.is_local || parsed.kind == SkillSourceKind::Local {
        return Err(SkillError::InvalidSpec(
            "本地路径无法通过远端网络拉取".to_owned(),
        ));
    }
    if parsed.is_ssh {
        if !allow_private_net {
            return Err(SkillError::InvalidSpec(
                "SSH Git 来源需要显式配置私有源放行策略".to_owned(),
            ));
        }
        let repo_url = parsed.repo_url.as_deref().unwrap_or("");
        if repo_url.is_empty() || repo_url.starts_with('-') || has_control_chars(repo_url) {
            return Err(SkillError::InvalidSpec("不安全的 SSH 仓库地址".to_owned()));
        }
        return Ok(());
    }
    let repo_url = parsed.repo_url.as_deref().unwrap_or("");
    validate_remote_fetch_url(repo_url, allow_private_net)
}

/// 异步校验远端 URL 及其 DNS 解析结果的全部 IP（防 DNS 重绑定绕过），并返回可固定建连的地址列表。
pub async fn validate_remote_fetch_url_with_dns(
    raw_url: &str,
    allow_private_net: bool,
) -> Result<(String, Vec<SocketAddr>), SkillError> {
    validate_remote_fetch_url(raw_url, allow_private_net)?;
    let u = Url::parse(raw_url.trim())
        .map_err(|err| SkillError::InvalidSpec(format!("非法远端 URL: {err}")))?;
    let host_raw = u
        .host_str()
        .ok_or_else(|| SkillError::InvalidSpec("远端 URL 缺少主机名".to_owned()))?;
    let host_clean = host_raw.trim_matches(|c| c == '[' || c == ']').to_owned();
    let port = u.port_or_known_default().unwrap_or(443);

    if let Ok(ip) = host_clean.parse::<IpAddr>() {
        validate_resolved_ip(ip, allow_private_net)?;
        return Ok((host_clean, vec![SocketAddr::new(ip, port)]));
    }

    let lookup_target = format!("{host_clean}:{port}");
    let resolved = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        tokio::net::lookup_host(lookup_target),
    )
    .await
    .map_err(|_| SkillError::InvalidSpec(format!("SSRF 校验 DNS 解析超时: {host_clean}")))?
    .map_err(|err| {
        SkillError::InvalidSpec(format!("SSRF 校验 DNS 解析失败 ({host_clean}): {err}"))
    })?;

    let mut v4_addrs: Vec<SocketAddr> = Vec::new();
    let mut v6_addrs: Vec<SocketAddr> = Vec::new();
    for addr in resolved {
        validate_resolved_ip(addr.ip(), allow_private_net)?;
        if addr.is_ipv4() {
            v4_addrs.push(addr);
        } else {
            v6_addrs.push(addr);
        }
    }
    v4_addrs.extend(v6_addrs);
    if v4_addrs.is_empty() {
        return Err(SkillError::InvalidSpec(format!(
            "SSRF 校验未解析出任何可用 IP: {host_clean}"
        )));
    }
    Ok((host_clean, v4_addrs))
}

/// 校验安全的 Git 分支/标签引用名。
pub fn validate_safe_git_ref(git_ref: &str) -> Result<(), SkillError> {
    let trimmed = git_ref.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('-')
        || trimmed.contains("..")
        || trimmed.contains([' ', '\t', '\r', '\n', '\\', '~', '^', ':', '?', '*', '['])
        || has_control_chars(trimmed)
    {
        return Err(SkillError::InvalidSpec(format!(
            "不安全的 Git 引用名: {git_ref:?}"
        )));
    }
    Ok(())
}

/// 校验安全的子路径。
pub fn validate_safe_subpath(sub: &str) -> Result<String, SkillError> {
    if sub.trim().starts_with('-') {
        return Err(SkillError::InvalidSpec(format!("不安全的子路径: {sub:?}")));
    }
    sanitize_archive_rel_path(sub)
}

/// 校验安全的技能选择器名称。
pub fn validate_safe_selector(sel: &str) -> Result<(), SkillError> {
    let trimmed = sel.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('-')
        || trimmed.contains("..")
        || trimmed.contains(['\\', '\0', '\r', '\n'])
        || has_control_chars(trimmed)
    {
        return Err(SkillError::InvalidSpec(format!(
            "不安全的技能选择器: {sel:?}"
        )));
    }
    Ok(())
}

/// 判断字符串是否像可识别的技能归档文件名。
pub fn is_archive_filename(s: &str) -> bool {
    let lower = s.to_ascii_lowercase();
    lower.ends_with(".zip") || lower.ends_with(".tar.gz") || lower.ends_with(".tgz")
}

fn is_safe_owner_repo(s: &str) -> bool {
    if s == "." || s == ".." || s.contains("..") {
        return false;
    }
    source_regexes()
        .owner_repo_seg
        .as_ref()
        .is_some_and(|re| re.is_match(s))
}

fn is_windows_drive_path(s: &str) -> bool {
    has_windows_drive_prefix(s) && matches!(s.as_bytes().get(2), Some(b'\\' | b'/'))
}

fn is_explicit_local_path(s: &str) -> bool {
    s.starts_with('/')
        || s.starts_with('\\')
        || s.starts_with("./")
        || s.starts_with("../")
        || s.starts_with(".\\")
        || s.starts_with("..\\")
        || s.starts_with("~/")
        || s.starts_with("~\\")
        || matches!(s, "." | ".." | "~")
}

fn has_control_chars(s: &str) -> bool {
    s.chars().any(|c| u32::from(c) < 0x20 || u32::from(c) == 0x7f)
}

/// 按 Shell 引号规则拆分单行命令字符串（支持单双引号与反斜杠转义）。
pub fn split_shell_args(input: &str) -> Result<Vec<String>, SkillError> {
    let mut args = Vec::new();
    let mut cur = String::new();
    let mut in_single = false;
    let mut in_double = false;
    let mut has_token = false;

    let mut chars = input.chars();
    while let Some(c) = chars.next() {
        if in_single {
            if c == '\'' {
                in_single = false;
            } else {
                cur.push(c);
            }
        } else if in_double {
            if c == '\\' {
                if let Some(next_c) = chars.next() {
                    cur.push(next_c);
                }
            } else if c == '"' {
                in_double = false;
            } else {
                cur.push(c);
            }
        } else {
            match c {
                '\'' => {
                    in_single = true;
                    has_token = true;
                }
                '"' => {
                    in_double = true;
                    has_token = true;
                }
                '\\' => {
                    if let Some(next_c) = chars.next() {
                        cur.push(next_c);
                        has_token = true;
                    }
                }
                ' ' | '\t' => {
                    if has_token {
                        args.push(std::mem::take(&mut cur));
                        has_token = false;
                    }
                }
                other => {
                    cur.push(other);
                    has_token = true;
                }
            }
        }
    }
    if in_single || in_double {
        return Err(SkillError::InvalidSpec("命令行包含未闭合的引号".to_owned()));
    }
    if has_token {
        args.push(cur);
    }
    Ok(args)
}
