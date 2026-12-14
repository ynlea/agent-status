//! 4 维度跨环境技能目录发现（原生 + Orca 多账号 + Windows->WSL 跨界 + 项目目录）与只读技能条目扫描。

use std::fs;
use std::io::Read as _;
use std::path::{Path, PathBuf};

use core_types::skill::{
    SkillClientEnv, SkillDeployMode, SKILL_MANAGED_BY_IDENTIFIER, SKILL_TRACKED_MANIFEST_FILENAME,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use serde::{Deserialize, Serialize};

use crate::clients::env::{
    canonical_dir_key, dir_exists, effective_orca_data_dirs, effective_xdg_config_home,
    file_exists, is_absolute_cross_platform_path, is_cross_boundary_wsl_path, join_os_path,
    looks_like_windows_path, normalize_compare_path, parse_wsl_home_path, path_exists, SkillEnv,
    WslMode,
};
use crate::clients::path_safety::validate_project_binding_root;
use crate::clients::presets::{
    all_specs, candidate_global_targets, candidate_project_targets, effective_deploy_mode,
    env_or_home_dir, lookup_preset, lookup_spec, ProjectBinding, SkillClientSpec, SkillTargetRoot,
    TargetScope,
};
use crate::hash::{is_symlink_or_reparse, SKILL_QINGYA_MANIFEST_FILENAME};
use crate::SkillError;

pub const SKILL_MARKDOWN_FILENAME: &str = "SKILL.md";
const MAX_MANIFEST_READ_BYTES: u64 = 64 * 1024;
const MAX_HARD_SCAN_DEPTH: usize = 8;

/// 目标代理技能目录下单个条目的物理形态与托管状态。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SkillEntryKind {
    ManagedSymlink,
    ManagedCopy,
    ExternalSymlink,
    UnmanagedDir,
    RepoUnmanaged,
}

/// 受管副本追踪清单摘要（读取 `.agent-status-skill.json` 或 `.qingya-skill.json`）。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiscoveredManifest {
    #[serde(default)]
    pub skill_id: String,
    #[serde(default)]
    pub managed_by: String,
    #[serde(default, alias = "deployed_tree_sha256")]
    pub deployed_sha256: String,
    #[serde(default)]
    pub source_version: String,
    #[serde(default)]
    pub client_id: String,
}

/// 在某个代理技能根目录中扫描到的单个技能条目。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiscoveredSkill {
    pub name: String,
    pub path: String,
    pub canonical_path: String,
    pub skill_md_path: String,
    pub client_id: String,
    pub root_path: String,
    pub scope: TargetScope,
    pub origin: SkillClientEnv,
    pub entry_kind: SkillEntryKind,
    pub is_symlink: bool,
    pub is_junction: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_target: Option<String>,
    pub managed: bool,
    pub read_only: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manifest: Option<DiscoveredManifest>,
}

/// 多个编码代理共享同一个规范物理技能目录的联动关系。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedPhysicalDir {
    pub canonical_path: String,
    pub display_path: String,
    pub scope: TargetScope,
    pub origin: SkillClientEnv,
    pub universal: bool,
    pub client_ids: Vec<String>,
    pub target_labels: Vec<String>,
    pub active_clients: Vec<String>,
}

/// 跨环境目标目录发现范围选项。
#[derive(Debug, Clone)]
pub struct DiscoverOptions {
    pub client_ids: Vec<String>,
    pub projects: Vec<ProjectBinding>,
    pub include_orca: bool,
    pub include_wsl: bool,
    pub include_universal: bool,
}

impl Default for DiscoverOptions {
    fn default() -> Self {
        Self {
            client_ids: Vec::new(),
            projects: Vec::new(),
            include_orca: true,
            include_wsl: true,
            include_universal: true,
        }
    }
}

/// 全环境目标目录发现汇总报告。
#[derive(Debug, Clone, Default)]
pub struct DiscoveryReport {
    pub native_targets: Vec<SkillTargetRoot>,
    pub orca_targets: Vec<SkillTargetRoot>,
    pub wsl_targets: Vec<SkillTargetRoot>,
    pub project_targets: Vec<SkillTargetRoot>,
    pub all_targets: Vec<SkillTargetRoot>,
    pub shared_directories: Vec<SharedPhysicalDir>,
}

/// 在指定代理技能根目录下只读扫描所有包含 `SKILL.md` 的技能条目（绝不写入或修改磁盘）。
pub fn scan_skills_in_root(
    root: &SkillTargetRoot,
    central_store_dir: &str,
) -> Result<Vec<DiscoveredSkill>, SkillError> {
    if root.path.trim().is_empty() {
        return Err(SkillError::InvalidSpec("目标技能根目录为空".to_owned()));
    }
    let root_path = Path::new(&root.path);
    match fs::metadata(root_path) {
        Ok(meta) if meta.is_dir() => {}
        Ok(_) => return Ok(Vec::new()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(err) => return Err(SkillError::Io(err)),
    }

    let max_depth = root.max_scan_depth.clamp(1, MAX_HARD_SCAN_DEPTH);
    let mut reserved: HashSet<String> = HashSet::with_capacity(4);
    if let Some(spec) = lookup_preset(&root.client_id) {
        for r in spec.reserved_names {
            let low = r.trim().to_ascii_lowercase();
            if !low.is_empty() {
                reserved.insert(low);
            }
        }
    }
    reserved.insert(".trash".to_owned());
    reserved.insert(".staging".to_owned());

    let target_os = if looks_like_windows_path(&root.path) {
        "windows"
    } else {
        "linux"
    };
    let canon_central = if central_store_dir.trim().is_empty() {
        String::new()
    } else {
        canonical_dir_key(central_store_dir, target_os)
    };

    let mut visited: HashSet<String> = HashSet::with_capacity(8);
    visited.insert(canonical_dir_key(&root.path, target_os));

    let mut results = Vec::new();
    walk_scan_root(
        root,
        root_path,
        "",
        1,
        max_depth,
        &reserved,
        &canon_central,
        target_os,
        &mut visited,
        &mut results,
    );
    Ok(results)
}

#[expect(
    clippy::too_many_arguments,
    reason = "递归扫描内部状态显式传参，避免引入额外堆结构体分配"
)]
fn walk_scan_root(
    root: &SkillTargetRoot,
    cur_dir: &Path,
    rel_prefix: &str,
    depth: usize,
    max_depth: usize,
    reserved: &HashSet<String>,
    canon_central: &str,
    target_os: &str,
    visited: &mut HashSet<String>,
    results: &mut Vec<DiscoveredSkill>,
) {
    let Ok(rd) = fs::read_dir(cur_dir) else {
        return;
    };
    let mut names: Vec<std::ffi::OsString> = rd
        .filter_map(|res| res.ok().map(|e| e.file_name()))
        .collect();
    names.sort();

    for name_os in names {
        let name = name_os.to_string_lossy();
        if name.is_empty() || name.starts_with('.') {
            continue;
        }
        if depth == 1 && reserved.contains(&name.to_ascii_lowercase()) {
            continue;
        }
        let entry_path = cur_dir.join(&name_os);
        let Ok(lmeta) = fs::symlink_metadata(&entry_path) else {
            continue;
        };
        let is_symlink = lmeta.file_type().is_symlink();
        let is_reparse = !is_symlink && is_symlink_or_reparse(&lmeta);
        let target_is_dir = if lmeta.is_dir() {
            true
        } else if is_symlink || is_reparse {
            fs::metadata(&entry_path).is_ok_and(|m| m.is_dir())
        } else {
            false
        };
        if !target_is_dir {
            continue;
        }

        let rel_name = if rel_prefix.is_empty() {
            name.into_owned()
        } else {
            format!("{rel_prefix}/{name}")
        };

        let link_target = if is_symlink || is_reparse {
            fs::read_link(&entry_path).ok().map(|lt| {
                let lt_str = lt.to_string_lossy().into_owned();
                if is_absolute_cross_platform_path(&lt_str) {
                    lt_str
                } else {
                    cur_dir.join(lt).to_string_lossy().into_owned()
                }
            })
        } else {
            None
        };

        let entry_str = entry_path.to_string_lossy().into_owned();
        let mut canon_path = canonical_dir_key(&entry_str, target_os);
        if let Some(ref lt) = link_target {
            if canon_path == normalize_compare_path(&entry_str, target_os) {
                canon_path = canonical_dir_key(lt, target_os);
            }
        }

        let skill_md_path = entry_path.join(SKILL_MARKDOWN_FILENAME);
        if fs::metadata(&skill_md_path).is_ok_and(|m| m.is_file()) {
            let item = classify_discovered_skill(
                root,
                rel_name,
                entry_str,
                canon_path,
                skill_md_path.to_string_lossy().into_owned(),
                is_symlink,
                is_reparse,
                link_target,
                canon_central,
                target_os,
            );
            results.push(item);
            continue;
        }

        if depth < max_depth && visited.insert(canon_path.clone()) {
            walk_scan_root(
                root,
                &entry_path,
                &rel_name,
                depth + 1,
                max_depth,
                reserved,
                canon_central,
                target_os,
                visited,
                results,
            );
            let _ = visited.remove(&canon_path);
        }
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "分类函数直接承接单条扫描元数据，保持零额外包装结构体"
)]
fn classify_discovered_skill(
    root: &SkillTargetRoot,
    rel_name: String,
    entry_path: String,
    canon_path: String,
    skill_md_path: String,
    is_symlink: bool,
    is_junction: bool,
    link_target: Option<String>,
    canon_central: &str,
    target_os: &str,
) -> DiscoveredSkill {
    let mut item = DiscoveredSkill {
        name: rel_name,
        path: entry_path.clone(),
        canonical_path: canon_path.clone(),
        skill_md_path,
        client_id: root.client_id.clone(),
        root_path: root.path.clone(),
        scope: root.scope,
        origin: root.origin,
        entry_kind: SkillEntryKind::UnmanagedDir,
        is_symlink,
        is_junction,
        link_target: link_target.clone(),
        managed: false,
        read_only: false,
        manifest: None,
    };

    if is_symlink || is_junction {
        let target_check = link_target
            .as_deref()
            .map(|lt| canonical_dir_key(lt, target_os))
            .unwrap_or(canon_path);
        if !canon_central.is_empty() && is_canonical_child_path(canon_central, &target_check) {
            item.entry_kind = SkillEntryKind::ManagedSymlink;
            item.managed = true;
            item.read_only = false;
            return item;
        }
        item.entry_kind = SkillEntryKind::ExternalSymlink;
        item.managed = false;
        item.read_only = root.scope == TargetScope::Project;
        return item;
    }

    for fname in [
        SKILL_TRACKED_MANIFEST_FILENAME,
        SKILL_QINGYA_MANIFEST_FILENAME,
    ] {
        let mpath = Path::new(&entry_path).join(fname);
        if let Some(manifest) = read_discovered_manifest_bounded(&mpath) {
            if is_qingya_managed_manifest(&manifest) {
                item.entry_kind = SkillEntryKind::ManagedCopy;
                item.managed = true;
                item.read_only = false;
                item.manifest = Some(manifest);
                return item;
            }
        }
    }

    if root.scope == TargetScope::Project {
        item.entry_kind = SkillEntryKind::RepoUnmanaged;
        item.managed = false;
        item.read_only = true;
    } else {
        item.entry_kind = SkillEntryKind::UnmanagedDir;
        item.managed = false;
        item.read_only = false;
    }
    item
}

fn read_discovered_manifest_bounded(path: &Path) -> Option<DiscoveredManifest> {
    let file = fs::File::open(path).ok()?;
    let mut buf = Vec::new();
    file.take(MAX_MANIFEST_READ_BYTES + 1)
        .read_to_end(&mut buf)
        .ok()?;
    if buf.is_empty() || u64::try_from(buf.len()).unwrap_or(u64::MAX) > MAX_MANIFEST_READ_BYTES {
        return None;
    }
    serde_json::from_slice::<DiscoveredManifest>(&buf).ok()
}

fn is_qingya_managed_manifest(m: &DiscoveredManifest) -> bool {
    if m.skill_id.trim().is_empty() {
        return false;
    }
    let by = m.managed_by.trim().to_ascii_lowercase();
    by == SKILL_MANAGED_BY_IDENTIFIER || by == "qingya" || by == "agent-status" || by == "qingya-skills"
}

fn is_canonical_child_path(parent_canon: &str, child_canon: &str) -> bool {
    let p = parent_canon.trim_end_matches('/');
    let c = child_canon.trim_end_matches('/');
    if p.is_empty() || c.is_empty() || p == c {
        return false;
    }
    c.starts_with(&format!("{p}/"))
}

/// 执行 4 维度全环境技能目标发现（原生 + Orca 多账号 + WSL 跨界 + 项目目录），并计算共享物理目录映射。
pub fn discover_targets(env: &SkillEnv, opts: &DiscoverOptions) -> DiscoveryReport {
    let nenv = env.normalized();
    let specs = select_specs_for_discovery(&nenv, &opts.client_ids);
    let spec_ids: Vec<String> = specs.iter().map(|s| s.id.clone()).collect();

    let mut report = DiscoveryReport::default();

    if nenv.wsl_mode != WslMode::WslOnly {
        for spec in &specs {
            let Ok(targets) = candidate_global_targets(&spec.id, &nenv) else {
                continue;
            };
            for t in targets {
                if !opts.include_universal && t.universal && !t.primary {
                    continue;
                }
                report.native_targets.push(t);
            }
        }
        if opts.include_orca {
            report.orca_targets =
                discover_orca_targets(&nenv, &report.native_targets, &spec_ids);
        }
    }

    if opts.include_wsl && nenv.wsl_mode != WslMode::NativeOnly {
        let mut wsl = discover_wsl_targets(&nenv, &spec_ids);
        if !opts.include_universal {
            wsl.retain(|t| !(t.universal && !t.primary));
        }
        report.wsl_targets = wsl;
    }

    if !opts.projects.is_empty() {
        let mut proj = discover_project_targets(&nenv, &opts.projects, &spec_ids);
        if !opts.include_universal {
            proj.retain(|t| !(t.universal && !t.primary));
        }
        report.project_targets = proj;
    }

    let total = report.native_targets.len()
        + report.orca_targets.len()
        + report.wsl_targets.len()
        + report.project_targets.len();
    report.all_targets = Vec::with_capacity(total);
    report.all_targets.extend(report.native_targets.clone());
    report.all_targets.extend(report.orca_targets.clone());
    report.all_targets.extend(report.wsl_targets.clone());
    report.all_targets.extend(report.project_targets.clone());

    report.shared_directories = detect_shared_physical_dirs(&report.all_targets, &nenv.target_os);
    annotate_shared_clients(&mut report.native_targets, &report.shared_directories, &nenv.target_os);
    annotate_shared_clients(&mut report.orca_targets, &report.shared_directories, &nenv.target_os);
    annotate_shared_clients(&mut report.wsl_targets, &report.shared_directories, &nenv.target_os);
    annotate_shared_clients(&mut report.project_targets, &report.shared_directories, &nenv.target_os);
    annotate_shared_clients(&mut report.all_targets, &report.shared_directories, &nenv.target_os);

    report
}

fn select_specs_for_discovery(nenv: &SkillEnv, client_ids: &[String]) -> Vec<SkillClientSpec> {
    if client_ids.is_empty() {
        return all_specs(nenv);
    }
    let mut out = Vec::new();
    let mut seen: HashSet<String> = HashSet::with_capacity(client_ids.len());
    for raw in client_ids {
        if let Some(spec) = lookup_spec(nenv, raw) {
            if seen.insert(spec.id.clone()) {
                out.push(spec);
            }
        }
    }
    out
}

fn list_non_hidden_subdirs_safe(parent: &Path) -> Vec<PathBuf> {
    let Ok(rd) = fs::read_dir(parent) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry_res in rd {
        let Ok(ent) = entry_res else {
            continue;
        };
        let name = ent.file_name();
        let name_str = name.to_string_lossy();
        if name_str.is_empty() || name_str.starts_with('.') {
            continue;
        }
        let p = ent.path();
        if fs::metadata(&p).is_ok_and(|m| m.is_dir()) {
            out.push(p);
        }
    }
    out.sort();
    out
}

/// 发现 Orca 托管的多账号与独立会话槽位技能根目录（Claude / Codex / OpenCode / Antigravity）。
pub fn discover_orca_targets(
    env: &SkillEnv,
    existing_targets: &[SkillTargetRoot],
    client_ids: &[String],
) -> Vec<SkillTargetRoot> {
    let nenv = env.normalized();
    let mut want_set: HashSet<String> = HashSet::with_capacity(4);
    if client_ids.is_empty() {
        for cid in ["claude-code", "codex", "opencode", "antigravity"] {
            want_set.insert(cid.to_owned());
        }
    } else {
        for raw in client_ids {
            if let Some(spec) = lookup_spec(&nenv, raw) {
                want_set.insert(spec.id);
            }
        }
    }

    let mut seen_by_client: HashMap<String, HashSet<String>> = HashMap::with_capacity(4);
    let mut mark_seen = |client_id: &str, p: &str| -> bool {
        if p.trim().is_empty() {
            return true;
        }
        let key = canonical_dir_key(p, &nenv.target_os);
        if key.is_empty() {
            return true;
        }
        let set = seen_by_client
            .entry(client_id.to_owned())
            .or_default();
        !set.insert(key)
    };

    for t in existing_targets {
        let _ = mark_seen(&t.client_id, &t.path);
    }

    let orca_dirs = effective_orca_data_dirs(&nenv);
    let mut out = Vec::new();

    let mut append_orca_target = |spec: &SkillClientSpec, account_id: String, dir: PathBuf| {
        let dir_str = dir.to_string_lossy().into_owned();
        if dir_str.trim().is_empty() || mark_seen(&spec.id, &dir_str) {
            return;
        }
        let cross_boundary = is_cross_boundary_wsl_path(&dir_str);
        let exists = dir_exists(&dir_str);
        let depth = spec.max_scan_depth.max(1);
        let wsl_info = if cross_boundary {
            parse_wsl_home_path(&dir_str)
        } else {
            None
        };
        out.push(SkillTargetRoot {
            client_id: spec.id.clone(),
            display_name: spec.display_name.clone(),
            label: format!("{} (Orca: {account_id})", spec.display_name),
            path: dir_str.clone(),
            canonical_path: canonical_dir_key(&dir_str, &nenv.target_os),
            scope: TargetScope::Global,
            origin: SkillClientEnv::Orca,
            primary: false,
            universal: false,
            cross_boundary,
            effective_mode: effective_deploy_mode(spec, TargetScope::Global, cross_boundary, None),
            account_id: Some(account_id),
            wsl_distro: wsl_info.as_ref().map(|w| w.distro.clone()),
            wsl_user: wsl_info.as_ref().map(|w| w.user.clone()),
            project_id: None,
            project_root: None,
            exists,
            installed: true,
            max_scan_depth: depth,
            shared_with_clients: Vec::new(),
        });
    };

    // 1. Claude Code Orca profiles / accounts
    if want_set.contains("claude-code") {
        if let Some(spec) = lookup_preset("claude-code") {
            let native_claude = canonical_dir_key(
                &env_or_home_dir(&nenv, "CLAUDE_CONFIG_DIR", &[".claude"]),
                &nenv.target_os,
            );
            for orca_dir in &orca_dirs {
                let orca_path = Path::new(orca_dir);
                for acct_dir in list_non_hidden_subdirs_safe(&orca_path.join("claude-profiles")) {
                    let acct_id = acct_dir
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let bases = [acct_dir.join("home"), acct_dir.clone()];
                    for skills_dir in discover_orca_account_skills(
                        &bases,
                        &["projects", "settings.json"],
                        &native_claude,
                        &nenv.target_os,
                    ) {
                        append_orca_target(&spec, format!("profile/{acct_id}"), skills_dir);
                    }
                }
                for acct_dir in list_non_hidden_subdirs_safe(&orca_path.join("claude-accounts")) {
                    let acct_id = acct_dir
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let bases = [
                        acct_dir.join("auth"),
                        acct_dir.join("home"),
                        acct_dir.clone(),
                    ];
                    for skills_dir in discover_orca_account_skills(
                        &bases,
                        &["projects", "settings.json"],
                        &native_claude,
                        &nenv.target_os,
                    ) {
                        append_orca_target(&spec, acct_id.clone(), skills_dir);
                    }
                }
            }
        }
    }

    // 2. Codex Orca accounts / runtime-home
    if want_set.contains("codex") {
        if let Some(spec) = lookup_preset("codex") {
            let native_codex = canonical_dir_key(
                &env_or_home_dir(&nenv, "CODEX_HOME", &[".codex"]),
                &nenv.target_os,
            );
            for orca_dir in &orca_dirs {
                let orca_path = Path::new(orca_dir);
                for acct_dir in list_non_hidden_subdirs_safe(&orca_path.join("codex-accounts")) {
                    let acct_id = acct_dir
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let bases = [acct_dir.join("home"), acct_dir.clone()];
                    for skills_dir in discover_orca_account_skills(
                        &bases,
                        &["sessions", "config.toml"],
                        &native_codex,
                        &nenv.target_os,
                    ) {
                        append_orca_target(&spec, acct_id.clone(), skills_dir);
                    }
                }
                let runtime_bases = [
                    (
                        "runtime-home",
                        orca_path.join("codex-runtime-home").join("home"),
                    ),
                    (
                        "runtime-home/active",
                        orca_path
                            .join("codex-runtime-home")
                            .join("active")
                            .join("host")
                            .join("home"),
                    ),
                ];
                for (label, base) in runtime_bases {
                    let skills_dir = base.join("skills");
                    if dir_exists(&skills_dir.to_string_lossy())
                        || (dir_exists(&base.join("sessions").to_string_lossy())
                            && canonical_dir_key(&base.to_string_lossy(), &nenv.target_os)
                                != native_codex)
                    {
                        append_orca_target(&spec, label.to_owned(), skills_dir);
                    }
                }
            }
        }
    }

    // 3. OpenCode Orca managed-data-accounts
    if want_set.contains("opencode") {
        if let Some(spec) = lookup_preset("opencode") {
            let native_oc = canonical_dir_key(
                &join_os_path(&nenv.target_os, &effective_xdg_config_home(&nenv), &["opencode"]),
                &nenv.target_os,
            );
            for orca_dir in &orca_dirs {
                let oc_root = Path::new(orca_dir)
                    .join("managed-data-accounts")
                    .join("opencode");
                for acct_dir in list_non_hidden_subdirs_safe(&oc_root) {
                    let acct_id = acct_dir
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let mut found_existing = false;
                    let candidates = [
                        acct_dir.join("config").join("opencode").join("skills"),
                        acct_dir.join("config").join("skills"),
                        acct_dir.join("data").join("opencode").join("skills"),
                        acct_dir.join("opencode").join("skills"),
                        acct_dir.join("skills"),
                    ];
                    for c in candidates {
                        if dir_exists(&c.to_string_lossy()) {
                            append_orca_target(&spec, acct_id.clone(), c);
                            found_existing = true;
                        }
                    }
                    if !found_existing {
                        for base in [
                            acct_dir.join("config").join("opencode"),
                            acct_dir.join("data").join("opencode"),
                        ] {
                            let base_str = base.to_string_lossy();
                            if dir_exists(&base_str)
                                && canonical_dir_key(&base_str, &nenv.target_os) != native_oc
                            {
                                append_orca_target(&spec, acct_id.clone(), base.join("skills"));
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    // 4. Antigravity Orca slots & fallback ~/.gemini/sessions/<slot>
    if want_set.contains("antigravity") {
        if let Some(spec) = lookup_preset("antigravity") {
            for orca_dir in &orca_dirs {
                let orca_path = Path::new(orca_dir);
                for slot_dir in list_non_hidden_subdirs_safe(&orca_path.join("agy-sessions")) {
                    let slot_id = slot_dir
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let mut found = false;
                    for c in [slot_dir.join("config").join("skills"), slot_dir.join("skills")] {
                        if dir_exists(&c.to_string_lossy()) {
                            append_orca_target(&spec, format!("slot/{slot_id}"), c);
                            found = true;
                        }
                    }
                    if !found && is_antigravity_slot_dir(&slot_dir) {
                        append_orca_target(
                            &spec,
                            format!("slot/{slot_id}"),
                            slot_dir.join("skills"),
                        );
                    }
                }
                for (label, dir) in [
                    (
                        "agy-chat",
                        orca_path.join("antigravity-agy-chat").join("antigravity-acp"),
                    ),
                    (
                        "chat",
                        orca_path.join("antigravity-chat").join("antigravity-acp"),
                    ),
                ] {
                    let skills_dir = dir.join("skills");
                    if dir_exists(&skills_dir.to_string_lossy()) || is_antigravity_slot_dir(&dir) {
                        append_orca_target(&spec, label.to_owned(), skills_dir);
                    }
                }
            }
            if !nenv.home_dir.is_empty() {
                let fallback_sessions =
                    join_os_path(&nenv.target_os, &nenv.home_dir, &[".gemini", "sessions"]);
                for slot_dir in list_non_hidden_subdirs_safe(Path::new(&fallback_sessions)) {
                    let slot_id = slot_dir
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let skills_dir = slot_dir.join("skills");
                    if dir_exists(&skills_dir.to_string_lossy())
                        || is_antigravity_slot_dir(&slot_dir)
                    {
                        append_orca_target(&spec, format!("session-slot/{slot_id}"), skills_dir);
                    }
                }
            }
        }
    }

    out
}

fn discover_orca_account_skills(
    config_bases: &[PathBuf],
    marker_names: &[&str],
    native_cfg_canon: &str,
    target_os: &str,
) -> Vec<PathBuf> {
    let mut existing = Vec::new();
    for base in config_bases {
        let skills_dir = base.join("skills");
        if dir_exists(&skills_dir.to_string_lossy()) {
            existing.push(skills_dir);
        }
    }
    if !existing.is_empty() {
        return existing;
    }
    for base in config_bases {
        let base_str = base.to_string_lossy();
        if !dir_exists(&base_str) {
            continue;
        }
        if !native_cfg_canon.is_empty() && canonical_dir_key(&base_str, target_os) == native_cfg_canon
        {
            continue;
        }
        if marker_names
            .iter()
            .any(|m| path_exists(&base.join(m).to_string_lossy()))
        {
            return vec![base.join("skills")];
        }
    }
    Vec::new()
}

fn is_antigravity_slot_dir(dir: &Path) -> bool {
    dir_exists(&dir.join("brain").to_string_lossy())
        || file_exists(&dir.join("conversation_summaries.db").to_string_lossy())
}

/// 为每个 WSL 发行版用户家目录发现 Linux 布局技能目录（全部强制 `cross_boundary=true` 与 `Copy` 模式）。
pub fn discover_wsl_targets(env: &SkillEnv, client_ids: &[String]) -> Vec<SkillTargetRoot> {
    let nenv = env.normalized();
    if nenv.wsl_mode == WslMode::NativeOnly || nenv.wsl_homes.is_empty() {
        return Vec::new();
    }
    let specs = select_specs_for_discovery(&nenv, client_ids);
    let spec_ids: Vec<String> = specs.iter().map(|s| s.id.clone()).collect();

    let mut out = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    for wh in &nenv.wsl_homes {
        let wsl_env = SkillEnv {
            home_dir: wh.home_dir.clone(),
            app_data_dir: join_os_path("linux", &wh.home_dir, &[".config"]),
            target_os: "linux".to_owned(),
            inherit_host_env: false,
            wsl_mode: WslMode::NativeOnly,
            ..SkillEnv::default()
        };

        let mut per_home = Vec::new();
        for spec in &specs {
            if spec.custom {
                continue;
            }
            let Ok(targets) = candidate_global_targets(&spec.id, &wsl_env) else {
                continue;
            };
            for mut t in targets {
                t.origin = SkillClientEnv::Wsl;
                t.cross_boundary = true;
                t.effective_mode = SkillDeployMode::Copy;
                t.wsl_distro = Some(wh.distro.clone());
                t.wsl_user = Some(wh.user.clone());
                t.label = format!("{} (WSL: {}/{})", t.label, wh.distro, wh.user);
                t.canonical_path = canonical_dir_key(&t.path, "windows");
                let dedupe_key = format!("{}\0{}", t.client_id, t.canonical_path);
                if seen.insert(dedupe_key) {
                    per_home.push(t);
                }
            }
        }

        let orca_targets = discover_orca_targets(&wsl_env, &per_home, &spec_ids);
        for mut t in orca_targets {
            t.origin = SkillClientEnv::Wsl;
            t.cross_boundary = true;
            t.effective_mode = SkillDeployMode::Copy;
            t.wsl_distro = Some(wh.distro.clone());
            t.wsl_user = Some(wh.user.clone());
            t.label = format!("{} (WSL: {}/{})", t.label, wh.distro, wh.user);
            t.canonical_path = canonical_dir_key(&t.path, "windows");
            let dedupe_key = format!("{}\0{}", t.client_id, t.canonical_path);
            if seen.insert(dedupe_key) {
                per_home.push(t);
            }
        }

        out.extend(per_home);
    }
    out
}

/// 为已注册逻辑项目解析各代理的项目级技能目录。
pub fn discover_project_targets(
    env: &SkillEnv,
    projects: &[ProjectBinding],
    client_ids: &[String],
) -> Vec<SkillTargetRoot> {
    let nenv = env.normalized();
    if projects.is_empty() {
        return Vec::new();
    }
    let specs = select_specs_for_discovery(&nenv, client_ids);
    let mut out = Vec::new();
    let mut seen_root: HashSet<String> = HashSet::with_capacity(projects.len());

    for b in projects {
        let Ok(clean_root) = validate_project_binding_root(&b.root_path) else {
            continue;
        };
        let root_key = canonical_dir_key(&clean_root, &nenv.target_os);
        if !seen_root.insert(root_key) {
            continue;
        }
        let mut binding = b.clone();
        binding.root_path = clean_root;
        for spec in &specs {
            if let Ok(targets) = candidate_project_targets(&spec.id, &binding, &nenv) {
                out.extend(targets);
            }
        }
    }
    out
}

/// 检测被 >= 2 个不同代理共享的规范物理技能目录（如 `~/.agents/skills`、`~/.copilot/skills`）。
pub fn detect_shared_physical_dirs(
    targets: &[SkillTargetRoot],
    target_os: &str,
) -> Vec<SharedPhysicalDir> {
    struct Acc {
        canon_path: String,
        display_path: String,
        scope: TargetScope,
        origin: SkillClientEnv,
        universal: bool,
        clients: HashSet<String>,
        active: HashSet<String>,
        labels: HashSet<String>,
    }

    let mut groups: HashMap<String, Acc> = HashMap::new();
    for t in targets {
        let canon = if t.canonical_path.trim().is_empty() {
            canonical_dir_key(&t.path, target_os)
        } else {
            t.canonical_path.clone()
        };
        if canon.is_empty() {
            continue;
        }
        let acc = groups.entry(canon.clone()).or_insert_with(|| Acc {
            canon_path: canon,
            display_path: t.path.clone(),
            scope: t.scope,
            origin: t.origin,
            universal: t.universal,
            clients: HashSet::new(),
            active: HashSet::new(),
            labels: HashSet::new(),
        });
        if t.universal {
            acc.universal = true;
        }
        acc.clients.insert(t.client_id.clone());
        if t.installed || (t.exists && !t.universal) {
            acc.active.insert(t.client_id.clone());
        }
        if !t.label.is_empty() {
            acc.labels.insert(t.label.clone());
        }
    }

    let mut out = Vec::new();
    for acc in groups.into_values() {
        if acc.clients.len() < 2 {
            continue;
        }
        let mut client_ids: Vec<String> = acc.clients.into_iter().collect();
        client_ids.sort();
        let mut active_clients: Vec<String> = acc.active.into_iter().collect();
        active_clients.sort();
        let mut target_labels: Vec<String> = acc.labels.into_iter().collect();
        target_labels.sort();
        out.push(SharedPhysicalDir {
            canonical_path: acc.canon_path,
            display_path: acc.display_path,
            scope: acc.scope,
            origin: acc.origin,
            universal: acc.universal,
            client_ids,
            target_labels,
            active_clients,
        });
    }

    out.sort_by(|a, b| a.canonical_path.cmp(&b.canonical_path));
    out
}

fn annotate_shared_clients(
    targets: &mut [SkillTargetRoot],
    shared: &[SharedPhysicalDir],
    target_os: &str,
) {
    if targets.is_empty() || shared.is_empty() {
        return;
    }
    let mut by_canon: HashMap<&str, &[String]> = HashMap::with_capacity(shared.len());
    for s in shared {
        by_canon.insert(s.canonical_path.as_str(), s.client_ids.as_slice());
    }
    for t in targets {
        let canon = if t.canonical_path.is_empty() {
            canonical_dir_key(&t.path, target_os)
        } else {
            t.canonical_path.clone()
        };
        if let Some(&cids) = by_canon.get(canon.as_str()) {
            t.shared_with_clients = cids
                .iter()
                .filter(|cid| cid.as_str() != t.client_id.as_str())
                .cloned()
                .collect();
        }
    }
}
