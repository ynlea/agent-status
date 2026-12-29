//! 本机技能中央受管库（`~/.qingya/skills/`）与 30 代理 Fail-Closed 投影协调引擎。

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, RwLock};

use core_types::skill::{
    is_valid_skill_slug, SkillApplyAction, SkillApplyActionKind, SkillAssignment,
    SkillAuditSummary, SkillClientEnv, SkillClientStatus, SkillConfigSyncEnvelope, SkillConflict,
    SkillConflictAction, SkillConflictKind, SkillDeployMode, SkillDeployedItem,
    SkillListSnapshotsResult, SkillPreviewApplyResult, SkillReadFileResult, SkillRecord,
    SkillResolveConflictResult, SkillRestoreSnapshotResult, SkillScanCandidate,
    SkillScanDuplicateGroup, SkillScanResult, SkillScope, SkillSettings, SkillSnapshotKind,
    SkillSnapshotMeta, SkillTargetState, SKILL_MAX_SNAPSHOTS_PER_MACHINE,
    SKILL_READ_FILE_MAX_BYTES,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use sha2::{Digest, Sha256};

use crate::audit::{audit_dir, audit_files, enforce_high_risk_policy, MAX_AUDIT_TEXT_BYTES};
use crate::bundle::{pack_tar_gz_bytes, unpack_archive_bytes, BundleOptions};
use crate::clients::discovery::{
    discover_targets, scan_skills_in_root, DiscoverOptions, SKILL_MARKDOWN_FILENAME,
};
use crate::clients::env::{
    central_ownership_path, central_snapshots_dir, central_store_dir, resolve_central_skills_dir,
    SkillEnv,
};
use crate::clients::path_safety::{
    acquire_path_lock, resolve_whitelisted_skill_path, validate_contained_path,
    validate_target_root,
};
use crate::clients::presets::{
    effective_deploy_mode, lookup_spec, resolve_client_id, ProjectBinding, SkillClientSpec,
    SkillTargetRoot, TargetScope,
};
use crate::clients::snapshots::{
    create_snapshot_with_limit, list_snapshots as list_stored_snapshots,
    restore_snapshot as restore_stored, snapshot_matches_disk, RestoreSnapshotOptions,
    SnapshotRequest,
};
use crate::deploy::{
    apply_deploy, apply_remove, canonical_target_key, inspect_target_with_tree, plan_deploy,
    plan_remove, replace_dir_atomically, resolve_conflict as execute_resolve_conflict,
    DeployRequest, OwnershipLedger, RemoveRequest, ResolveConflictRequest,
};
use crate::frontmatter::{parse_skill_file, parse_skill_markdown, resolve_unpacked_skill_root};
use crate::hash::{
    compute_dir_stat_fingerprint, compute_tree_sha256, now_epoch_ms, scan_skill_dir_single_pass,
    sha256_hex, slugify_skill_name,
};
use crate::market::bundle_options_from_settings;
use crate::{SkillError, SkillProjectionEngine};

const SKILL_READ_FILE_MAX_HASH_BYTES: u64 = 16 << 20;

/// 细粒度技能扫描过滤选项（对齐远程 `skill_scan` 命令参数）。
#[derive(Debug, Clone)]
pub struct SkillScanOptions {
    pub include_orca: bool,
    pub include_wsl: bool,
    pub include_projects: bool,
    pub client_id: Option<String>,
    pub project_id: Option<String>,
    pub include_unmanaged: bool,
    pub skip_candidates: bool,
}

impl Default for SkillScanOptions {
    fn default() -> Self {
        Self {
            include_orca: true,
            include_wsl: true,
            include_projects: true,
            client_id: None,
            project_id: None,
            include_unmanaged: true,
            skip_candidates: false,
        }
    }
}

/// 冲突解决兜底定位提示（当进程重启导致内存 `last_conflicts` 清空时使用）。
#[derive(Debug, Clone, Default)]
pub struct ConflictResolveHint {
    pub skill_id: Option<String>,
    pub skill_slug: Option<String>,
    pub client_id: Option<String>,
    pub target_key: Option<String>,
    pub target_path: Option<String>,
}

/// 单技能目录的进程内增量分析缓存（按元数据指纹失效，避免未改动技能重复读盘/哈希/审计）。
#[derive(Debug, Clone)]
struct CachedSkillAnalysis {
    stat_fp: String,
    tree_sha256: String,
    file_count: usize,
    total_bytes: i64,
    audit: SkillAuditSummary,
    name: Option<String>,
    description: Option<String>,
    warnings: Vec<String>,
}

/// 本机 30 代理多环境技能投影引擎（实现 `SkillProjectionEngine` 契约）。
pub struct LocalSkillProjectionEngine {
    machine_id: String,
    env: SkillEnv,
    data_dir: PathBuf,
    store_dir: PathBuf,
    ownership_path: PathBuf,
    snapshot_dir: PathBuf,
    envelope: RwLock<SkillConfigSyncEnvelope>,
    last_conflicts: RwLock<Vec<SkillConflict>>,
    project_write_allowlist: RwLock<HashSet<String>>,
    scan_cache: Mutex<HashMap<PathBuf, CachedSkillAnalysis>>,
    op_mu: Mutex<()>,
}

impl LocalSkillProjectionEngine {
    /// 基于指定设备 ID 与运行环境创建投影引擎（默认管理 `~/.qingya/skills/`）。
    pub fn new(machine_id: impl Into<String>, env: SkillEnv) -> Self {
        let machine_id = machine_id.into();
        let nenv = env.normalized();
        let data_dir_str = resolve_central_skills_dir(&nenv, None);
        let store_dir = PathBuf::from(central_store_dir(&data_dir_str));
        let ownership_path = PathBuf::from(central_ownership_path(&data_dir_str));
        let snapshot_dir = PathBuf::from(central_snapshots_dir(&data_dir_str));
        let data_dir = PathBuf::from(data_dir_str);

        let default_env = SkillConfigSyncEnvelope {
            version: 0,
            config_hash: String::new(),
            machine_id: machine_id.clone(),
            generated_at_ms: now_epoch_ms(),
            settings: SkillSettings::default(),
            skills: Vec::new(),
            assignments: Vec::new(),
            sources: Vec::new(),
            project_roots: BTreeMap::new(),
            resolved_secrets: BTreeMap::new(),
        };

        Self {
            machine_id,
            env: nenv,
            data_dir,
            store_dir,
            ownership_path,
            snapshot_dir,
            envelope: RwLock::new(default_env),
            last_conflicts: RwLock::new(Vec::new()),
            project_write_allowlist: RwLock::new(HashSet::new()),
            scan_cache: Mutex::new(HashMap::new()),
            op_mu: Mutex::new(()),
        }
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    pub fn store_dir(&self) -> &Path {
        &self.store_dir
    }

    pub fn ownership_path(&self) -> &Path {
        &self.ownership_path
    }

    pub fn snapshot_dir(&self) -> &Path {
        &self.snapshot_dir
    }

    /// 注入期望同步配置信封（含 `SkillSettings`、`SkillRecord`、`SkillAssignment` 与 `project_roots`）。
    pub fn set_envelope(&self, envelope: SkillConfigSyncEnvelope) {
        if let Ok(mut guard) = self.envelope.write() {
            *guard = envelope;
        }
    }

    /// 获取当前已加载同步配置信封的只读快照。
    pub fn envelope_snapshot(&self) -> SkillConfigSyncEnvelope {
        self.current_envelope()
    }

    /// 返回当前信封中本机需要分发但中央受管库缺失或内容哈希落后的技能记录列表。
    pub fn missing_or_stale_skills(&self) -> Vec<SkillRecord> {
        let envelope = self.current_envelope();
        let effective_assignments =
            resolve_machine_assignments(&envelope.assignments, &self.machine_id);
        let managed_set = managed_clients_for_machine(&envelope, &self.machine_id);
        let needed_ids: HashSet<&str> = effective_assignments
            .iter()
            .filter(|a| {
                a.enabled && is_client_managed(&a.client_id, &managed_set, &envelope.settings)
            })
            .map(|a| a.skill_id.as_str())
            .collect();

        let central_index = load_central_bundle_index(&self.data_dir);
        let mut out = Vec::new();
        for rec in &envelope.skills {
            if !rec.enabled || !is_valid_skill_slug(&rec.slug) {
                continue;
            }
            if rec.scope == SkillScope::DeviceLocal
                && rec
                    .machine_id
                    .as_deref()
                    .is_some_and(|mid| !mid.trim().is_empty() && mid.trim() != self.machine_id)
            {
                continue;
            }
            if !needed_ids.is_empty() && !needed_ids.contains(rec.id.as_str()) {
                continue;
            }
            let Some(want_bundle) = rec
                .bundle_sha256
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let central_dir = self.store_dir.join(&rec.slug);
            if !central_dir.is_dir() {
                out.push(rec.clone());
                continue;
            }
            let recorded_bundle = central_index.get(&rec.slug).map(String::as_str);
            if let Some(prev_bundle) = recorded_bundle {
                if !prev_bundle.eq_ignore_ascii_case(want_bundle) {
                    out.push(rec.clone());
                    continue;
                }
            }
            if let Some(want_tree) = rec
                .tree_sha256
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let cur_tree = compute_tree_sha256(&central_dir)
                    .ok()
                    .map(|h| h.tree_sha256);
                if cur_tree.as_deref() != Some(want_tree) {
                    out.push(rec.clone());
                }
            }
        }
        out
    }

    /// 记录指定 slug 当前已落盘至中央受管库的归档 SHA-256，用于后续更新比对。
    pub fn record_central_bundle_sha(&self, slug: &str, bundle_sha256: &str) {
        let s = slug.trim();
        let sha = bundle_sha256.trim().to_ascii_lowercase();
        if s.is_empty() || sha.is_empty() {
            return;
        }
        let mut index = load_central_bundle_index(&self.data_dir);
        index.insert(s.to_owned(), sha);
        save_central_bundle_index(&self.data_dir, &index);
    }

    /// 显式授予指定 `project_id` 项目目录写入授权（未授权项目默认仅只读发现）。
    pub fn set_project_write_enabled(&self, project_id: &str, enabled: bool) {
        if let Ok(mut guard) = self.project_write_allowlist.write() {
            if enabled {
                guard.insert(project_id.trim().to_owned());
            } else {
                let _ = guard.remove(project_id.trim());
            }
        }
    }

    /// 将本地技能目录经静态安全审计与高危阻断校验后原子写入中央受管库 `<data_dir>/store/<slug>/`。
    pub fn install_skill_dir_to_central(
        &self,
        slug: &str,
        src_dir: &Path,
        acknowledge_high_risk: bool,
    ) -> Result<(String, core_types::skill::SkillAuditSummary), SkillError> {
        if !is_valid_skill_slug(slug) {
            return Err(SkillError::InvalidSpec(format!("非法技能 slug: {slug:?}")));
        }
        let audit = audit_dir(src_dir)?;
        enforce_high_risk_policy(&audit, acknowledge_high_risk)?;
        let tree = compute_tree_sha256(src_dir)?;
        fs::create_dir_all(&self.store_dir)?;
        let dst_dir = self.store_dir.join(slug);
        replace_dir_atomically(src_dir, &dst_dir, None)?;
        Ok((tree.tree_sha256, audit))
    }

    /// 将 `.tar.gz` / `.zip` 归档安全解包、审计、校验高危放行后原子写入中央受管库 `<data_dir>/store/<slug>/`。
    pub fn install_archive_to_central(
        &self,
        slug: &str,
        archive_bytes: &[u8],
        opts: &BundleOptions,
        acknowledge_high_risk: bool,
    ) -> Result<(String, core_types::skill::SkillAuditSummary), SkillError> {
        if !is_valid_skill_slug(slug) {
            return Err(SkillError::InvalidSpec(format!("非法技能 slug: {slug:?}")));
        }
        let tmp = tempfile::tempdir()?;
        let _ = unpack_archive_bytes(archive_bytes, tmp.path(), opts)?;
        let skill_dir = resolve_unpacked_skill_root(tmp.path())
            .map(|(dir, _)| dir)
            .unwrap_or_else(|| tmp.path().to_path_buf());
        self.install_skill_dir_to_central(slug, &skill_dir, acknowledge_high_risk)
    }

    /// 返回最近一次扫描或投影记录的冲突列表。
    pub fn current_conflicts(&self) -> Vec<SkillConflict> {
        self.last_conflicts
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    fn current_envelope(&self) -> SkillConfigSyncEnvelope {
        self.envelope
            .read()
            .map(|g| g.clone())
            .unwrap_or_else(|p| p.into_inner().clone())
    }

    fn effective_env(&self, envelope: &SkillConfigSyncEnvelope) -> SkillEnv {
        let mut env = self.env.clone();
        if !envelope.settings.custom_clients.is_empty() {
            env.custom_clients = envelope.settings.custom_clients.clone();
        }
        env.normalized()
    }

    fn project_bindings(&self, envelope: &SkillConfigSyncEnvelope) -> Vec<ProjectBinding> {
        let writable = self
            .project_write_allowlist
            .read()
            .map(|g| g.clone())
            .unwrap_or_default();
        let assigned_projects: HashSet<&str> = envelope
            .assignments
            .iter()
            .filter(|a| a.enabled && a.scope == SkillScope::Project)
            .filter_map(|a| a.project_id.as_deref().map(str::trim).filter(|s| !s.is_empty()))
            .collect();
        envelope
            .project_roots
            .iter()
            .map(|(pid, root)| ProjectBinding {
                project_id: pid.clone(),
                name: pid.clone(),
                root_path: root.clone(),
                write_enabled: writable.contains(pid) || assigned_projects.contains(pid.as_str()),
            })
            .collect()
    }

    fn effective_max_snapshots(&self, envelope: &SkillConfigSyncEnvelope) -> usize {
        if envelope.settings.max_snapshots_per_machine > 0 {
            envelope.settings.max_snapshots_per_machine
        } else {
            SKILL_MAX_SNAPSHOTS_PER_MACHINE
        }
    }

    /// 按细粒度过滤选项扫描本机编码代理与技能目录（对齐远程 `skill_scan` 参数）。
    pub fn scan_targets_with_options(
        &self,
        opts: &SkillScanOptions,
    ) -> Result<SkillScanResult, SkillError> {
        let envelope = self.current_envelope();
        let client_env = self.effective_env(&envelope);
        let filter_project = opts
            .project_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let filter_client = opts
            .client_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|raw| resolve_client_id(raw).unwrap_or_else(|| raw.to_ascii_lowercase()));

        let projects = if opts.include_projects || filter_project.is_some() {
            self.project_bindings(&envelope)
                .into_iter()
                .filter(|p| {
                    filter_project
                        .as_deref()
                        .map_or(true, |want| p.project_id == want)
                })
                .collect()
        } else {
            Vec::new()
        };

        let report = discover_targets(
            &client_env,
            &DiscoverOptions {
                client_ids: filter_client.iter().cloned().collect(),
                projects,
                include_orca: opts.include_orca && filter_project.is_none(),
                include_wsl: opts.include_wsl && filter_project.is_none(),
                include_universal: filter_project.is_none(),
            },
        );

        let ledger = OwnershipLedger::load(&self.ownership_path).unwrap_or_default();
        let managed_set = managed_clients_for_machine(&envelope, &self.machine_id);
        let relevant_peers = collect_relevant_peer_clients(&report.all_targets, &managed_set);

        let mut hub_slugs: HashSet<String> = HashSet::new();
        for rec in &envelope.skills {
            hub_slugs.insert(rec.slug.clone());
        }
        if let Ok(rd) = fs::read_dir(&self.store_dir) {
            for ent in rd.flatten() {
                if ent.path().is_dir() {
                    hub_slugs.insert(ent.file_name().to_string_lossy().into_owned());
                }
            }
        }

        let store_dir_str = self.store_dir.to_string_lossy().into_owned();

        let universal_target = if filter_project.is_none() {
            report
                .all_targets
                .iter()
                .find(|t| {
                    t.universal
                        && t.scope == TargetScope::Global
                        && t.origin == SkillClientEnv::Native
                })
                .cloned()
        } else {
            None
        };

        let mut target_jobs: Vec<(SkillTargetRoot, bool)> = Vec::new();
        for tgt in &report.all_targets {
            if let Some(ref want_pid) = filter_project {
                if tgt.scope != TargetScope::Project
                    || tgt.project_id.as_deref() != Some(want_pid.as_str())
                {
                    continue;
                }
            }
            if let Some(ref want_cid) = filter_client {
                if tgt.client_id != *want_cid {
                    continue;
                }
            }
            if tgt.universal && !tgt.primary {
                continue;
            }
            let is_managed = is_client_managed(&tgt.client_id, &managed_set, &envelope.settings);
            if !opts.include_unmanaged && !is_managed && tgt.scope != TargetScope::Project {
                continue;
            }
            if !is_managed && !tgt.installed && tgt.origin != SkillClientEnv::Custom {
                continue;
            }
            if !tgt.primary && !tgt.installed && !tgt.exists {
                continue;
            }
            target_jobs.push((tgt.clone(), is_managed));
        }

        // 并行单次扫描所有目标目录：每个目录只枚举一次、每个技能只读盘分析一次。
        let scanned_targets: Vec<(SkillClientStatus, Vec<SkillScanCandidate>, Vec<SkillConflict>)> =
            if target_jobs.len() >= 2 {
                let worker_count = target_jobs.len().clamp(1, 8);
                let chunk_size = target_jobs.len().div_ceil(worker_count).max(1);
                std::thread::scope(|scope| {
                    let handles: Vec<_> = target_jobs
                        .chunks(chunk_size)
                        .map(|chunk| {
                            let client_env_ref = &client_env;
                            let envelope_ref = &envelope;
                            let ledger_ref = &ledger;
                            let peers_ref = &relevant_peers;
                            let hub_ref = &hub_slugs;
                            let store_ref = store_dir_str.as_str();
                            scope.spawn(move || {
                                let mut out = Vec::with_capacity(chunk.len());
                                for (tgt, is_managed) in chunk {
                                    out.push(self.scan_single_target_once(
                                        client_env_ref,
                                        tgt,
                                        *is_managed,
                                        None,
                                        envelope_ref,
                                        ledger_ref,
                                        peers_ref,
                                        hub_ref,
                                        store_ref,
                                        opts.skip_candidates,
                                    ));
                                }
                                out
                            })
                        })
                        .collect();
                    let mut all = Vec::with_capacity(target_jobs.len());
                    for h in handles {
                        if let Ok(batch) = h.join() {
                            all.extend(batch);
                        }
                    }
                    all
                })
            } else {
                let mut all = Vec::with_capacity(target_jobs.len());
                for (tgt, is_managed) in &target_jobs {
                    all.push(self.scan_single_target_once(
                        &client_env,
                        tgt,
                        *is_managed,
                        None,
                        &envelope,
                        &ledger,
                        &relevant_peers,
                        &hub_slugs,
                        &store_dir_str,
                        opts.skip_candidates,
                    ));
                }
                all
            };

        let mut clients_out = Vec::with_capacity(scanned_targets.len());
        let mut candidates = Vec::new();
        let mut conflicts = Vec::new();
        let mut seen_cand: HashSet<String> = HashSet::new();
        for (cs, target_cands, target_conflicts) in scanned_targets {
            clients_out.push(cs);
            for cand in target_cands {
                let dedupe_key = format!(
                    "{}\0{}\0{}",
                    cand.client_id,
                    cand.target_key.as_deref().unwrap_or(""),
                    cand.source_path
                );
                if seen_cand.insert(dedupe_key) {
                    candidates.push(cand);
                }
            }
            conflicts.extend(target_conflicts);
        }

        let universal_dir = universal_target.and_then(|ut| {
            if !(ut.exists || envelope.settings.sync_universal_global_dir) {
                return None;
            }
            let skip_u_cands = opts.skip_candidates
                || !(envelope.settings.sync_universal_global_dir && ut.exists);
            let (mut u_cs, u_cands, u_conflicts) = self.scan_single_target_once(
                &client_env,
                &ut,
                envelope.settings.sync_universal_global_dir,
                Some("universal"),
                &envelope,
                &ledger,
                &relevant_peers,
                &hub_slugs,
                &store_dir_str,
                skip_u_cands,
            );
            u_cs.client_id = "universal".to_owned();
            u_cs.display_name = Some("通用共享技能目录".to_owned());
            u_cs.target_key = Some("universal".to_owned());
            u_cs.environment = SkillClientEnv::Native;
            u_cs.installed = ut.exists;
            u_cs.managed = envelope.settings.sync_universal_global_dir;
            u_cs.universal = true;
            let mut all_peers = vec![ut.client_id.clone()];
            all_peers.extend(ut.shared_with_clients.clone());
            u_cs.shared_with_clients =
                filter_peer_clients(&all_peers, "universal", &relevant_peers);
            for cand in u_cands {
                let dedupe_key = format!(
                    "{}\0{}\0{}",
                    cand.client_id,
                    cand.target_key.as_deref().unwrap_or(""),
                    cand.source_path
                );
                if seen_cand.insert(dedupe_key) {
                    candidates.push(cand);
                }
            }
            conflicts.extend(u_conflicts);
            Some(u_cs)
        });

        let mut by_slug: BTreeMap<String, Vec<SkillScanCandidate>> = BTreeMap::new();
        for cand in &candidates {
            by_slug
                .entry(cand.slug.clone())
                .or_default()
                .push(cand.clone());
        }
        let mut duplicate_groups = Vec::new();
        for (slug, group) in by_slug {
            if group.len() < 2 {
                continue;
            }
            let mut hashes: HashSet<String> = HashSet::with_capacity(group.len());
            for item in &group {
                hashes.insert(item.tree_sha256.clone().unwrap_or_default());
            }
            duplicate_groups.push(SkillScanDuplicateGroup {
                slug,
                identical_content: hashes.len() <= 1,
                distinct_hash_count: hashes.len(),
                candidates: group,
            });
        }

        // 每次非裁剪全量扫描都刷新冲突缓存（包括清空已解决的陈旧冲突）。
        if !opts.skip_candidates && filter_client.is_none() && filter_project.is_none() {
            if let Ok(mut guard) = self.last_conflicts.write() {
                *guard = conflicts.clone();
            }
        }

        Ok(SkillScanResult {
            machine_id: self.machine_id.clone(),
            central_store_dir: Some(store_dir_str),
            clients: clients_out,
            universal_dir,
            candidates,
            duplicate_groups,
            conflicts,
            scanned_at_ms: now_epoch_ms(),
        })
    }

    /// 扩展单文件只读读取：支持按 `skill_id` 解析 slug，并支持读取受管中央库或白名单代理目录文件。
    pub fn read_skill_file_with_target(
        &self,
        skill_id: Option<&str>,
        skill_slug: Option<&str>,
        client_id: Option<&str>,
        target_path: Option<&str>,
        relative_path: &str,
        max_bytes: usize,
    ) -> Result<SkillReadFileResult, SkillError> {
        let envelope = self.current_envelope();
        let matched_rec = skill_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(|sid| envelope.skills.iter().find(|r| r.id == sid));
        let resolved_slug = skill_slug
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or_else(|| matched_rec.map(|r| r.slug.clone()));
        let resolved_skill_id = skill_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or_else(|| {
                resolved_slug.as_deref().and_then(|sl| {
                    envelope
                        .skills
                        .iter()
                        .find(|r| r.slug == sl)
                        .map(|r| r.id.clone())
                })
            });

        // 若显式指定目标目录与代理，优先在白名单目录校验后安全读取（支持未纳管或本地修改目录）。
        if let (Some(cid), Some(tp)) = (
            client_id.map(str::trim).filter(|s| !s.is_empty()),
            target_path.map(str::trim).filter(|s| !s.is_empty()),
        ) {
            let client_env = self.effective_env(&envelope);
            let projects = self.project_bindings(&envelope);
            let tp_path = Path::new(tp);
            let parent = tp_path
                .parent()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            let dir_name = tp_path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let (_, safe_dir) = resolve_whitelisted_skill_path(
                &client_env,
                cid,
                &parent,
                &dir_name,
                false,
                &projects,
            )?;
            let mut res = read_bounded_skill_file_in_dir(
                Path::new(&safe_dir),
                resolved_slug.as_deref().unwrap_or(&dir_name),
                relative_path,
                max_bytes,
            )?;
            res.skill_id = resolved_skill_id;
            return Ok(res);
        }

        let slug = resolved_slug
            .as_deref()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| SkillError::InvalidSpec("缺少 skill_slug 或有效的 skill_id".to_owned()))?;
        let mut res = self.read_skill_file(slug, relative_path, max_bytes)?;
        res.skill_id = resolved_skill_id;
        Ok(res)
    }

    /// 解决冲突并返回可选的新采纳归档 `.tar.gz` 字节（`AdoptToHub` 时由调用方上传中心服务端）。
    pub fn resolve_conflict_with_bundle(
        &self,
        conflict_id: &str,
        action: SkillConflictAction,
        hint: Option<&ConflictResolveHint>,
    ) -> Result<(SkillResolveConflictResult, Option<Vec<u8>>), SkillError> {
        let _op_guard = match self.op_mu.lock() {
            Ok(g) => g,
            Err(p) => p.into_inner(),
        };
        let cid = conflict_id.trim();
        let envelope = self.current_envelope();
        let client_env = self.effective_env(&envelope);
        let projects = self.project_bindings(&envelope);

        let cached = self
            .last_conflicts
            .read()
            .ok()
            .and_then(|g| g.iter().find(|c| c.id == cid).cloned());

        let conflict = match cached {
            Some(c) => c,
            None => {
                // 重启后内存缓存为空时：优先按显式 hint 构造，否则立即重扫一次以找回冲突记录。
                if let Some(h) = hint.filter(|h| {
                    h.client_id.as_deref().is_some_and(|s| !s.trim().is_empty())
                        && h.target_path.as_deref().is_some_and(|s| !s.trim().is_empty())
                }) {
                    let tp = h.target_path.clone().unwrap_or_default();
                    let derived_slug = h
                        .skill_slug
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                        .or_else(|| {
                            Path::new(&tp)
                                .file_name()
                                .map(|n| skill_slug_from_discovered_name(&n.to_string_lossy()))
                        })
                        .unwrap_or_default();
                    SkillConflict {
                        id: cid.to_owned(),
                        skill_id: h.skill_id.clone(),
                        skill_slug: derived_slug,
                        machine_id: Some(self.machine_id.clone()),
                        client_id: h.client_id.clone().unwrap_or_default(),
                        target_key: h.target_key.clone(),
                        target_path: tp,
                        kind: SkillConflictKind::ManagedDirty,
                        state: SkillTargetState::ManagedDirty,
                        expected_tree_sha256: None,
                        deployed_tree_sha256: None,
                        local_tree_sha256: None,
                        message: None,
                        detected_at_ms: now_epoch_ms(),
                    }
                } else {
                    let rescanned = self.scan_targets_with_options(&SkillScanOptions::default())?;
                    rescanned
                        .conflicts
                        .into_iter()
                        .find(|c| c.id == cid)
                        .ok_or_else(|| SkillError::NotFound(format!("未找到待解决冲突: {cid}")))?
                }
            }
        };

        let root_path = Path::new(&conflict.target_path)
            .parent()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();

        let (target_root, resolved_target) = resolve_whitelisted_skill_path(
            &client_env,
            &conflict.client_id,
            &root_path,
            &conflict.skill_slug,
            true,
            &projects,
        )?;
        let spec = lookup_spec(&client_env, &target_root.client_id).ok_or_else(|| {
            SkillError::InvalidSpec(format!("未知技能代理: {:?}", target_root.client_id))
        })?;

        fs::create_dir_all(&self.store_dir)?;
        let central_dir = self.store_dir.join(&conflict.skill_slug);

        let rec_opt = envelope.skills.iter().find(|r| {
            conflict
                .skill_id
                .as_deref()
                .is_some_and(|sid| r.id == sid)
                || r.slug == conflict.skill_slug
        });
        let skill_id = conflict
            .skill_id
            .clone()
            .or_else(|| rec_opt.map(|r| r.id.clone()))
            .unwrap_or_else(|| conflict.skill_slug.clone());

        let tk = conflict
            .target_key
            .clone()
            .unwrap_or_else(|| skill_target_key(&target_root));
        let ref_id = skill_target_ref_id(&target_root);

        // 优先匹配真实的 SkillAssignment（保留分配级 deploy_mode 覆盖），无匹配时回落默认分配。
        let eff_assignments = resolve_machine_assignments(&envelope.assignments, &self.machine_id);
        let matched_assign = eff_assignments
            .iter()
            .find(|a| {
                a.skill_id == skill_id
                    && a.client_id == target_root.client_id
                    && ((target_root.scope == TargetScope::Project
                        && a.scope == SkillScope::Project
                        && a.project_id == target_root.project_id)
                        || (target_root.scope != TargetScope::Project
                            && a.scope != SkillScope::Project))
                    && (a.target_key.as_deref().map_or(true, |k| k.is_empty() || k == tk))
            })
            .cloned()
            .unwrap_or_else(|| SkillAssignment {
                id: None,
                skill_id: skill_id.clone(),
                machine_id: Some(self.machine_id.clone()),
                client_id: target_root.client_id.clone(),
                target_key: (!tk.is_empty()).then_some(tk.clone()),
                scope: if target_root.scope == TargetScope::Project {
                    SkillScope::Project
                } else {
                    SkillScope::Global
                },
                project_id: target_root.project_id.clone(),
                enabled: true,
                deploy_mode: None,
                clear_machine_overrides: false,
                updated_at_ms: None,
            });

        let desired_mode = match rec_opt {
            Some(rec) => resolve_effective_deploy_mode(
                &spec,
                &target_root,
                rec,
                &matched_assign,
                &envelope.settings,
            ),
            None => effective_deploy_mode(
                &spec,
                target_root.scope,
                target_root.cross_boundary,
                matched_assign.deploy_mode,
            ),
        };

        let max_snaps = self.effective_max_snapshots(&envelope);
        let mut ledger = OwnershipLedger::load(&self.ownership_path).unwrap_or_default();
        let mut snap_fn = |_p: &Path| -> Result<String, SkillError> {
            let snap = create_snapshot_with_limit(
                &client_env,
                Some(&self.snapshot_dir),
                &SnapshotRequest {
                    client_id: target_root.client_id.clone(),
                    root_path: target_root.path.clone(),
                    skill_name: conflict.skill_slug.clone(),
                    reason: format!("conflict_overwrite:{cid}"),
                    kind: SkillSnapshotKind::Overwrite,
                    projects: projects.clone(),
                },
                max_snaps,
                None,
            )?;
            Ok(snap.id)
        };

        let outcome = execute_resolve_conflict(
            ResolveConflictRequest {
                action,
                skill_id: skill_id.clone(),
                skill_slug: conflict.skill_slug.clone(),
                client_id: target_root.client_id.clone(),
                target_key: (!tk.is_empty()).then_some(tk),
                ref_id: Some(ref_id),
                skills_parent_dir: PathBuf::from(&target_root.path),
                central_skill_dir: central_dir.clone(),
                deploy_mode: desired_mode,
                cross_boundary: target_root.cross_boundary,
                bundle_sha256: rec_opt.and_then(|r| r.bundle_sha256.clone()),
                source_version: rec_opt.and_then(|r| r.version.clone()),
                snapshot_fn: Some(&mut snap_fn),
            },
            &mut ledger,
        )?;

        ledger.save(&self.ownership_path)?;

        let (adopted_bundle_sha256, adopted_bundle_bytes) =
            if action == SkillConflictAction::AdoptToHub {
                let bopts = bundle_options_from_settings(&envelope.settings);
                match pack_tar_gz_bytes(&central_dir, &bopts) {
                    Ok((bytes, meta)) => {
                        self.record_central_bundle_sha(&conflict.skill_slug, &meta.sha256);
                        (Some(meta.sha256), Some(bytes))
                    }
                    Err(_) => (None, None),
                }
            } else {
                (None, None)
            };

        if let Ok(mut guard) = self.last_conflicts.write() {
            guard.retain(|c| c.id != cid);
        }

        Ok((
            SkillResolveConflictResult {
                ok: true,
                conflict_id: cid.to_owned(),
                action: outcome.action,
                skill_id: Some(skill_id),
                skill_slug: conflict.skill_slug,
                target_path: resolved_target,
                result_state: Some(outcome.result_state),
                snapshot_id: outcome.snapshot_id,
                adopted_tree_sha256: outcome.adopted_tree_sha256,
                adopted_bundle_sha256,
                audit: outcome.audit,
                config_version: envelope.version,
                error: None,
            },
            adopted_bundle_bytes,
        ))
    }

    /// 按可选 `skill_slug` 与 `client_id` 列出快照并补全 `skill_id`。
    pub fn list_snapshots_filtered(
        &self,
        skill_slug: Option<&str>,
        client_id: Option<&str>,
    ) -> Result<SkillListSnapshotsResult, SkillError> {
        let envelope = self.current_envelope();
        let slug_filter = skill_slug.map(str::trim).filter(|s| !s.is_empty());
        let snaps = list_stored_snapshots(&self.snapshot_dir, client_id)?;
        let items = snaps
            .into_iter()
            .filter(|s| slug_filter.map_or(true, |want| s.skill_name == want))
            .map(|s| {
                let matches = snapshot_matches_disk(&self.snapshot_dir, &s);
                let sid = envelope
                    .skills
                    .iter()
                    .find(|r| r.slug == s.skill_name)
                    .map(|r| r.id.clone());
                SkillSnapshotMeta {
                    id: s.id,
                    skill_id: sid,
                    skill_slug: s.skill_name,
                    client_id: Some(s.client_id),
                    target_key: None,
                    target_path: s.target_path,
                    kind: s.kind,
                    tree_sha256: s.tree_sha256,
                    file_count: s.file_count,
                    total_bytes: s.total_bytes,
                    existed_before: s.existed_before,
                    matches_current: matches,
                    created_at_ms: s.created_at_ms,
                }
            })
            .collect();
        Ok(SkillListSnapshotsResult {
            machine_id: Some(self.machine_id.clone()),
            items,
        })
    }

    /// 将导入收编的原始未纳管目录替换为指向中央受管库的受管投影，并记入所有权账本。
    pub fn relink_imported_path(
        &self,
        skill_id: &str,
        slug: &str,
        source_path: &str,
        bundle_sha256: Option<&str>,
    ) -> Result<bool, SkillError> {
        let _op_guard = match self.op_mu.lock() {
            Ok(g) => g,
            Err(p) => p.into_inner(),
        };
        let envelope = self.current_envelope();
        let client_env = self.effective_env(&envelope);
        let projects = self.project_bindings(&envelope);
        let report = discover_targets(
            &client_env,
            &DiscoverOptions {
                client_ids: Vec::new(),
                projects: projects.clone(),
                include_orca: true,
                include_wsl: true,
                include_universal: true,
            },
        );
        let src_p = Path::new(source_path);
        let Some(parent) = src_p.parent() else {
            return Ok(false);
        };
        let parent_norm = fs::canonicalize(parent).unwrap_or_else(|_| parent.to_path_buf());
        let Some(tgt) = report.all_targets.iter().find(|t| {
            let tp = Path::new(&t.path);
            let tnorm = fs::canonicalize(tp).unwrap_or_else(|_| tp.to_path_buf());
            tnorm == parent_norm
        }) else {
            return Ok(false);
        };
        let Some(spec) = lookup_spec(&client_env, &tgt.client_id) else {
            return Ok(false);
        };
        let central_dir = self.store_dir.join(slug);
        if !central_dir.is_dir() {
            return Ok(false);
        }
        let max_snaps = self.effective_max_snapshots(&envelope);
        if let Err(err) = create_snapshot_with_limit(
            &client_env,
            Some(&self.snapshot_dir),
            &SnapshotRequest {
                client_id: tgt.client_id.clone(),
                root_path: tgt.path.clone(),
                skill_name: slug.to_owned(),
                reason: format!("import_relink:{skill_id}"),
                kind: SkillSnapshotKind::Overwrite,
                projects,
            },
            max_snaps,
            None,
        ) {
            tracing::warn!(
                client_id = %tgt.client_id,
                slug = %slug,
                error = %err,
                "导入重连前创建回滚快照失败，继续尝试重连"
            );
        }
        let desired_mode = effective_deploy_mode(
            &spec,
            tgt.scope,
            tgt.cross_boundary,
            envelope.settings.agent_deploy_modes.get(&tgt.client_id).copied(),
        );
        let tk = skill_target_key(tgt);
        let ref_id = skill_target_ref_id(tgt);
        let mut ledger = OwnershipLedger::load(&self.ownership_path).unwrap_or_default();
        let _path_guard = acquire_path_lock(source_path, &client_env.effective_os());
        let res = apply_deploy(
            &DeployRequest {
                skill_id: skill_id.to_owned(),
                skill_slug: slug.to_owned(),
                client_id: tgt.client_id.clone(),
                target_key: (!tk.is_empty()).then_some(tk),
                ref_id: Some(ref_id),
                skills_parent_dir: parent.to_path_buf(),
                central_skill_dir: central_dir,
                deploy_mode: desired_mode,
                cross_boundary: tgt.cross_boundary,
                bundle_sha256: bundle_sha256.map(str::to_owned),
                source_version: None,
                force_overwrite: true,
            },
            &mut ledger,
        )?;
        ledger.save(&self.ownership_path)?;
        Ok(res.applied)
    }

    /// 读取并复用按元数据指纹缓存的技能分析结果；未命中时单次遍历读盘完成哈希、解析与安全审计。
    fn analyze_skill_cached(
        &self,
        skill_dir: &Path,
        skill_md_path: &Path,
        slug: &str,
        need_audit_and_md: bool,
    ) -> Option<CachedSkillAnalysis> {
        let (real_root, stat_fp) = compute_dir_stat_fingerprint(skill_dir).ok()?;
        if let Ok(guard) = self.scan_cache.lock() {
            if let Some(hit) = guard.get(&real_root) {
                if hit.stat_fp == stat_fp && (!need_audit_and_md || hit.name.is_some()) {
                    return Some(hit.clone());
                }
            }
        }

        let pass = scan_skill_dir_single_pass(&real_root, MAX_AUDIT_TEXT_BYTES).ok()?;
        let audit = if need_audit_and_md {
            audit_files(&pass.audit_files)
        } else {
            SkillAuditSummary::default()
        };

        let mut name = None;
        let mut description = None;
        let mut warnings = Vec::new();
        if need_audit_and_md {
            let mut parsed_opt = None;
            if let Ok(rel) = skill_md_path.strip_prefix(&real_root) {
                let rel_slash = rel.to_string_lossy().replace('\\', "/");
                if let Some(bytes) = pass.audit_files.get(&rel_slash) {
                    parsed_opt = parse_skill_markdown(bytes).ok();
                }
            }
            if parsed_opt.is_none() {
                if let Some(bytes) = pass.audit_files.get(SKILL_MARKDOWN_FILENAME) {
                    parsed_opt = parse_skill_markdown(bytes).ok();
                }
            }
            let parsed = parsed_opt.or_else(|| parse_skill_file(skill_md_path).ok());
            let mut resolved_name = slug.to_owned();
            if let Some(p) = parsed {
                if !p.frontmatter.name.trim().is_empty() {
                    resolved_name = p.frontmatter.name;
                }
                if !p.frontmatter.description.is_empty() {
                    description = Some(p.frontmatter.description);
                }
                warnings.extend(p.warnings);
            }
            name = Some(resolved_name);
        }

        let entry = CachedSkillAnalysis {
            stat_fp: pass.stat_fp,
            tree_sha256: pass.tree.tree_sha256,
            file_count: pass.tree.file_count,
            total_bytes: pass.tree.total_bytes,
            audit,
            name,
            description,
            warnings,
        };
        if let Ok(mut guard) = self.scan_cache.lock() {
            guard.insert(real_root, entry.clone());
        }
        Some(entry)
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "单次遍历目标目录同时生成客户端状态、候选与冲突列表"
    )]
    fn scan_single_target_once(
        &self,
        client_env: &SkillEnv,
        tgt: &SkillTargetRoot,
        is_managed: bool,
        client_id_override: Option<&str>,
        envelope: &SkillConfigSyncEnvelope,
        ledger: &OwnershipLedger,
        relevant_peers: &HashSet<String>,
        hub_slugs: &HashSet<String>,
        store_dir_str: &str,
        skip_candidates: bool,
    ) -> (SkillClientStatus, Vec<SkillScanCandidate>, Vec<SkillConflict>) {
        let cid = client_id_override.unwrap_or(&tgt.client_id);
        let tk = if client_id_override == Some("universal") {
            "universal".to_owned()
        } else {
            skill_target_key(tgt)
        };
        let ref_id = if client_id_override == Some("universal") {
            "universal".to_owned()
        } else {
            skill_target_ref_id(tgt)
        };
        let spec = lookup_spec(client_env, cid);

        let mut eff_mode = tgt.effective_mode;
        if let (Some(ref sp), Some(&ov)) = (&spec, envelope.settings.agent_deploy_modes.get(cid)) {
            eff_mode = effective_deploy_mode(sp, tgt.scope, tgt.cross_boundary, Some(ov));
        }

        let mut cs = SkillClientStatus {
            client_id: tgt.client_id.clone(),
            display_name: Some(tgt.display_name.clone()),
            target_key: (!tk.is_empty()).then_some(tk.clone()),
            environment: tgt.origin,
            account_label: target_account_label(tgt),
            installed: tgt.installed,
            managed: is_managed,
            universal: tgt.universal,
            cross_boundary: tgt.cross_boundary,
            skills_dir: tgt.path.clone(),
            canonical_dir: Some(tgt.canonical_path.clone()),
            shared_with_clients: filter_peer_clients(
                &tgt.shared_with_clients,
                &tgt.client_id,
                relevant_peers,
            ),
            default_deploy_mode: spec.as_ref().map(|s| s.default_deploy_mode),
            effective_deploy_mode: Some(eff_mode),
            managed_count: 0,
            unmanaged_count: 0,
            conflict_count: 0,
            reload_hint: spec
                .as_ref()
                .map(|s| s.reload_hint.clone())
                .filter(|s| !s.is_empty()),
            notes: spec
                .as_ref()
                .map(|s| s.notes.clone())
                .filter(|s| !s.is_empty()),
            project_id: tgt.project_id.clone(),
            deployed_skills: Vec::new(),
        };

        let mut cands = Vec::new();
        let mut conflicts = Vec::new();

        let Ok(discovered) = scan_skills_in_root(tgt, store_dir_str) else {
            return (cs, cands, conflicts);
        };

        for d in discovered {
            let slug = skill_slug_from_discovered_name(&d.name);
            let central_dir = self.store_dir.join(&slug);
            let analysis = self.analyze_skill_cached(
                Path::new(&d.path),
                Path::new(&d.skill_md_path),
                &slug,
                !skip_candidates,
            );
            let precomputed_tree = analysis.as_ref().map(|a| a.tree_sha256.as_str());
            let insp = inspect_target_with_tree(
                Path::new(&d.path),
                &central_dir,
                ledger,
                &ref_id,
                precomputed_tree,
            )
            .ok();

            let (state, deploy_mode, tree_hash, skill_id) = match insp.as_ref() {
                Some(i) => {
                    let sid = i
                        .manifest
                        .as_ref()
                        .map(|m| m.skill_id.clone())
                        .filter(|s| !s.is_empty())
                        .or_else(|| {
                            d.manifest
                                .as_ref()
                                .map(|m| m.skill_id.clone())
                                .filter(|s| !s.is_empty())
                        });
                    (i.state, i.deploy_mode, i.current_tree_sha256.clone(), sid)
                }
                None if d.managed => {
                    let dm = if d.is_symlink {
                        SkillDeployMode::Symlink
                    } else if d.is_junction {
                        SkillDeployMode::Junction
                    } else {
                        SkillDeployMode::Copy
                    };
                    (
                        SkillTargetState::ManagedClean,
                        Some(dm),
                        precomputed_tree.map(str::to_owned),
                        d.manifest.as_ref().map(|m| m.skill_id.clone()),
                    )
                }
                None => (
                    SkillTargetState::UnmanagedExternal,
                    Some(SkillDeployMode::External),
                    precomputed_tree.map(str::to_owned),
                    None,
                ),
            };

            if matches!(
                state,
                SkillTargetState::ManagedClean
                    | SkillTargetState::ManagedDirty
                    | SkillTargetState::SharedByOtherAgent
            ) {
                cs.managed_count += 1;
            } else {
                cs.unmanaged_count += 1;
            }

            cs.deployed_skills.push(SkillDeployedItem {
                skill_id,
                slug: d.name.clone(),
                name: None,
                path: d.path.clone(),
                state,
                deploy_mode,
                tree_sha256: tree_hash.clone(),
                read_only: d.read_only,
                updated_at_ms: None,
            });

            if skip_candidates {
                continue;
            }

            let cand_tree = tree_hash.or_else(|| precomputed_tree.map(str::to_owned));
            let (name, description, warnings, file_count, total_bytes, audit_sum) =
                match analysis {
                    Some(a) => (
                        a.name.or_else(|| Some(slug.clone())),
                        a.description,
                        a.warnings,
                        a.file_count,
                        a.total_bytes,
                        a.audit,
                    ),
                    None => (
                        Some(slug.clone()),
                        None,
                        Vec::new(),
                        0,
                        0,
                        SkillAuditSummary::default(),
                    ),
                };

            let cand_id = make_stable_candidate_id(cid, &tk, &d.path);
            cands.push(SkillScanCandidate {
                id: cand_id.clone(),
                slug: slug.clone(),
                name,
                description,
                client_id: cid.to_owned(),
                target_key: (!tk.is_empty()).then_some(tk.clone()),
                environment: tgt.origin,
                source_path: d.path.clone(),
                canonical_path: Some(d.canonical_path),
                state,
                tree_sha256: cand_tree.clone(),
                file_count,
                total_bytes,
                read_only: d.read_only,
                project_id: tgt.project_id.clone(),
                already_in_hub: hub_slugs.contains(&slug),
                audit: audit_sum,
                warnings,
            });

            if state == SkillTargetState::ManagedDirty {
                cs.conflict_count += 1;
                conflicts.push(SkillConflict {
                    id: cand_id,
                    skill_id: None,
                    skill_slug: slug,
                    machine_id: Some(self.machine_id.clone()),
                    client_id: cid.to_owned(),
                    target_key: (!tk.is_empty()).then_some(tk.clone()),
                    target_path: d.path,
                    kind: SkillConflictKind::ManagedDirty,
                    state,
                    expected_tree_sha256: None,
                    deployed_tree_sha256: insp.and_then(|i| i.deployed_tree_sha256),
                    local_tree_sha256: cand_tree,
                    message: Some("检测到受管副本在本地被修改".to_owned()),
                    detected_at_ms: now_epoch_ms(),
                });
            }
        }
        (cs, cands, conflicts)
    }
}

impl SkillProjectionEngine for LocalSkillProjectionEngine {
    fn scan_targets(
        &self,
        include_orca: bool,
        include_wsl: bool,
        include_projects: bool,
    ) -> Result<SkillScanResult, SkillError> {
        self.scan_targets_with_options(&SkillScanOptions {
            include_orca,
            include_wsl,
            include_projects,
            ..SkillScanOptions::default()
        })
    }

    fn preview_or_apply(&self, apply: bool) -> Result<SkillPreviewApplyResult, SkillError> {
        let _op_guard = match self.op_mu.lock() {
            Ok(g) => g,
            Err(p) => p.into_inner(),
        };
        let dry_run = !apply;
        let envelope = self.current_envelope();
        if !dry_run {
            fs::create_dir_all(&self.store_dir)?;
        }

        let client_env = self.effective_env(&envelope);
        let projects = self.project_bindings(&envelope);
        let report = discover_targets(
            &client_env,
            &DiscoverOptions {
                client_ids: Vec::new(),
                projects: projects.clone(),
                include_orca: true,
                include_wsl: true,
                include_universal: true,
            },
        );

        let mut ledger = OwnershipLedger::load(&self.ownership_path).unwrap_or_default();

        let mut skills_by_id: HashMap<String, SkillRecord> =
            HashMap::with_capacity(envelope.skills.len());
        for rec in &envelope.skills {
            if !is_valid_skill_slug(&rec.slug) {
                continue;
            }
            if rec.scope == SkillScope::DeviceLocal
                && rec
                    .machine_id
                    .as_deref()
                    .is_some_and(|mid| !mid.trim().is_empty() && mid.trim() != self.machine_id)
            {
                continue;
            }
            skills_by_id.insert(rec.id.clone(), rec.clone());
        }

        let effective_assignments = resolve_machine_assignments(&envelope.assignments, &self.machine_id);
        let managed_set = managed_clients_for_machine(&envelope, &self.machine_id);

        let mut actions: Vec<SkillApplyAction> = Vec::new();
        let mut conflicts: Vec<SkillConflict> = Vec::new();
        let mut desired_refs: HashMap<String, HashSet<String>> = HashMap::new();
        let mut applied_count: usize = 0;
        let mut skipped_count: usize = 0;

        for a in &effective_assignments {
            if !a.enabled {
                continue;
            }
            if !is_client_managed(&a.client_id, &managed_set, &envelope.settings) {
                skipped_count += 1;
                continue;
            }
            let Some(rec) = skills_by_id.get(&a.skill_id) else {
                continue;
            };
            if !rec.enabled {
                continue;
            }
            let central_dir = self.store_dir.join(&rec.slug);
            if !central_dir.is_dir() {
                skipped_count += 1;
                continue;
            }

            let matched_targets =
                match_assignment_targets(a, &report.all_targets, &envelope.settings, &client_env);
            if matched_targets.is_empty() {
                skipped_count += 1;
                continue;
            }

            for tgt in matched_targets {
                let Some(spec) = lookup_spec(&client_env, &tgt.client_id) else {
                    skipped_count += 1;
                    continue;
                };
                if tgt.origin == SkillClientEnv::Project
                    && validate_target_root(&client_env, &tgt.client_id, &tgt.path, true, &projects)
                        .is_err()
                {
                    skipped_count += 1;
                    continue;
                }

                let desired_mode =
                    resolve_effective_deploy_mode(&spec, &tgt, rec, a, &envelope.settings);
                let tk = skill_target_key(&tgt);
                let ref_id = skill_target_ref_id(&tgt);
                let parent_path = PathBuf::from(&tgt.path);
                let target_path = parent_path.join(&rec.slug);
                let canon_key = canonical_target_key(&parent_path, &rec.slug);
                desired_refs
                    .entry(canon_key.clone())
                    .or_default()
                    .insert(ref_id.clone());

                let deploy_req = DeployRequest {
                    skill_id: rec.id.clone(),
                    skill_slug: rec.slug.clone(),
                    client_id: tgt.client_id.clone(),
                    target_key: (!tk.is_empty()).then_some(tk.clone()),
                    ref_id: Some(ref_id.clone()),
                    skills_parent_dir: parent_path,
                    central_skill_dir: central_dir.clone(),
                    deploy_mode: desired_mode,
                    cross_boundary: tgt.cross_boundary,
                    bundle_sha256: rec.bundle_sha256.clone(),
                    source_version: rec.version.clone(),
                    force_overwrite: false,
                };

                let max_snaps = self.effective_max_snapshots(&envelope);
                if dry_run {
                    let _path_guard =
                        acquire_path_lock(&target_path.to_string_lossy(), &client_env.effective_os());
                    let Ok(plan) = plan_deploy(&deploy_req, &ledger) else {
                        skipped_count += 1;
                        continue;
                    };
                    if let Some(mut cf) = plan.conflict {
                        cf.machine_id = Some(self.machine_id.clone());
                        conflicts.push(cf);
                    }
                    actions.push(SkillApplyAction {
                        skill_id: rec.id.clone(),
                        skill_slug: rec.slug.clone(),
                        client_id: tgt.client_id.clone(),
                        target_key: (!tk.is_empty()).then_some(tk),
                        target_path: plan.target_path.to_string_lossy().into_owned(),
                        action: plan.action,
                        deploy_mode: Some(plan.desired_deploy_mode),
                        previous_state: Some(plan.previous_state),
                        result_state: None,
                        shared_ref_count: ledger.active_ref_count(&plan.canonical_key),
                        snapshot_id: None,
                        reason: Some(plan.reason),
                    });
                    continue;
                }

                // 更新已存在的受管目标前先创建 Apply 滚动快照（释放路径锁后再调快照避免重入死锁）。
                let before_apply_snap_id = {
                    let will_update = {
                        let _pg = acquire_path_lock(
                            &target_path.to_string_lossy(),
                            &client_env.effective_os(),
                        );
                        plan_deploy(&deploy_req, &ledger)
                            .ok()
                            .is_some_and(|p| p.action == SkillApplyActionKind::Update)
                    };
                    if will_update {
                        create_snapshot_with_limit(
                            &client_env,
                            Some(&self.snapshot_dir),
                            &SnapshotRequest {
                                client_id: tgt.client_id.clone(),
                                root_path: tgt.path.clone(),
                                skill_name: rec.slug.clone(),
                                reason: format!("before_apply:{}", rec.id),
                                kind: SkillSnapshotKind::Apply,
                                projects: projects.clone(),
                            },
                            max_snaps,
                            None,
                        )
                        .ok()
                        .map(|s| s.id)
                    } else {
                        None
                    }
                };

                let _path_guard =
                    acquire_path_lock(&target_path.to_string_lossy(), &client_env.effective_os());
                let res = match apply_deploy(&deploy_req, &mut ledger) {
                    Ok(r) => r,
                    Err(err) => {
                        tracing::warn!(
                            skill = %rec.slug,
                            client = %tgt.client_id,
                            error = %err,
                            "部署技能至代理目录失败"
                        );
                        skipped_count += 1;
                        continue;
                    }
                };
                if res.applied {
                    applied_count += 1;
                }
                if let Some(mut cf) = res.conflict {
                    cf.machine_id = Some(self.machine_id.clone());
                    conflicts.push(cf);
                }
                actions.push(SkillApplyAction {
                    skill_id: rec.id.clone(),
                    skill_slug: rec.slug.clone(),
                    client_id: tgt.client_id.clone(),
                    target_key: (!tk.is_empty()).then_some(tk),
                    target_path: res.target_path.to_string_lossy().into_owned(),
                    action: res.action,
                    deploy_mode: res.effective_mode,
                    previous_state: Some(res.previous_state),
                    result_state: Some(res.result_state),
                    shared_ref_count: res.shared_ref_count,
                    snapshot_id: if res.applied {
                        before_apply_snap_id
                    } else {
                        None
                    },
                    reason: res.reason,
                });
            }
        }

        // 清理已停用或取消分配的历史受管引用（共享物理目录走引用计数扣减，绝不误删其他代理仍在使用的技能）。
        let mut stale_refs: Vec<(String, crate::deploy::OwnershipEntry, String)> = Vec::new();
        for (canon_key, ent) in &ledger.entries {
            for ref_id in &ent.refs {
                let still_desired = desired_refs
                    .get(canon_key)
                    .is_some_and(|set| set.contains(ref_id));
                if !still_desired {
                    stale_refs.push((canon_key.clone(), ent.clone(), ref_id.clone()));
                }
            }
        }

        for (_canon_key, ent, ref_id) in stale_refs {
            if !is_valid_skill_slug(&ent.skill_slug) || ent.target_path.trim().is_empty() {
                continue;
            }
            let (client_id, tk) = split_skill_ref_id(&ref_id);
            let target_p = PathBuf::from(&ent.target_path);
            let parent_dir = target_p
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| PathBuf::from("."));
            let central_dir = ent
                .central_path
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| self.store_dir.join(&ent.skill_slug));

            if validate_target_root(
                &client_env,
                &client_id,
                &parent_dir.to_string_lossy(),
                false,
                &projects,
            )
            .is_err()
            {
                skipped_count += 1;
                continue;
            }

            let rm_req = RemoveRequest {
                skill_id: ent.skill_id.clone(),
                skill_slug: ent.skill_slug.clone(),
                client_id: client_id.clone(),
                target_key: (!tk.is_empty()).then_some(tk.clone()),
                ref_id: Some(ref_id.clone()),
                skills_parent_dir: parent_dir.clone(),
                central_skill_dir: central_dir,
                force_remove: false,
            };

            if dry_run {
                let _path_guard = acquire_path_lock(&ent.target_path, &client_env.effective_os());
                let Ok(plan) = plan_remove(&rm_req, &ledger) else {
                    skipped_count += 1;
                    continue;
                };
                if let Some(mut cf) = plan.conflict {
                    cf.machine_id = Some(self.machine_id.clone());
                    conflicts.push(cf);
                }
                actions.push(SkillApplyAction {
                    skill_id: ent.skill_id,
                    skill_slug: ent.skill_slug,
                    client_id,
                    target_key: (!tk.is_empty()).then_some(tk),
                    target_path: plan.target_path.to_string_lossy().into_owned(),
                    action: plan.action,
                    deploy_mode: None,
                    previous_state: Some(plan.previous_state),
                    result_state: None,
                    shared_ref_count: plan.other_refs.len(),
                    snapshot_id: None,
                    reason: Some(plan.reason),
                });
                continue;
            }

            // 即将删除最后一个受管引用且真正移除磁盘对象前，先保留一条 Remove 滚动快照。
            let before_remove_snap_id = {
                let will_remove_fs = {
                    let _pg = acquire_path_lock(&ent.target_path, &client_env.effective_os());
                    plan_remove(&rm_req, &ledger)
                        .ok()
                        .is_some_and(|p| p.action == SkillApplyActionKind::Remove)
                };
                if will_remove_fs {
                    create_snapshot_with_limit(
                        &client_env,
                        Some(&self.snapshot_dir),
                        &SnapshotRequest {
                            client_id: client_id.clone(),
                            root_path: parent_dir.to_string_lossy().into_owned(),
                            skill_name: ent.skill_slug.clone(),
                            reason: format!("before_remove:{}", ent.skill_id),
                            kind: SkillSnapshotKind::Remove,
                            projects: projects.clone(),
                        },
                        self.effective_max_snapshots(&envelope),
                        None,
                    )
                    .ok()
                    .map(|s| s.id)
                } else {
                    None
                }
            };

            let _path_guard = acquire_path_lock(&ent.target_path, &client_env.effective_os());
            let res = match apply_remove(&rm_req, &mut ledger) {
                Ok(r) => r,
                Err(err) => {
                    tracing::warn!(skill = %ent.skill_slug, error = %err, "移除已停用技能失败");
                    skipped_count += 1;
                    continue;
                }
            };
            if res.removed_from_fs || res.action == SkillApplyActionKind::DecrementRef {
                applied_count += 1;
            }
            if let Some(mut cf) = res.conflict {
                cf.machine_id = Some(self.machine_id.clone());
                conflicts.push(cf);
            }
            actions.push(SkillApplyAction {
                skill_id: ent.skill_id,
                skill_slug: ent.skill_slug,
                client_id,
                target_key: (!tk.is_empty()).then_some(tk),
                target_path: res.target_path.to_string_lossy().into_owned(),
                action: res.action,
                deploy_mode: None,
                previous_state: Some(res.previous_state),
                result_state: Some(res.result_state),
                shared_ref_count: res.shared_ref_count,
                snapshot_id: if res.removed_from_fs {
                    before_remove_snap_id
                } else {
                    None
                },
                reason: res.reason,
            });
        }

        if !dry_run {
            ledger.save(&self.ownership_path)?;
            if let Ok(mut guard) = self.last_conflicts.write() {
                *guard = conflicts.clone();
            }
        }

        let conflict_count = conflicts.len();
        Ok(SkillPreviewApplyResult {
            ok: true,
            dry_run,
            config_version: envelope.version,
            actions,
            conflicts,
            applied_count,
            conflict_count,
            skipped_count,
            error: None,
        })
    }

    fn read_skill_file(
        &self,
        skill_slug: &str,
        relative_path: &str,
        max_bytes: usize,
    ) -> Result<SkillReadFileResult, SkillError> {
        let slug = skill_slug.trim();
        if !is_valid_skill_slug(slug) {
            return Err(SkillError::InvalidSpec(format!("非法技能 slug: {slug:?}")));
        }
        let skill_dir = self.store_dir.join(slug);
        let _ = validate_contained_path(&self.store_dir, &skill_dir)?;
        read_bounded_skill_file_in_dir(&skill_dir, slug, relative_path, max_bytes)
    }

    fn resolve_conflict(
        &self,
        conflict_id: &str,
        action: SkillConflictAction,
    ) -> Result<SkillResolveConflictResult, SkillError> {
        self.resolve_conflict_with_bundle(conflict_id, action, None)
            .map(|(res, _)| res)
    }

    fn list_snapshots(&self) -> Result<SkillListSnapshotsResult, SkillError> {
        self.list_snapshots_filtered(None, None)
    }

    fn restore_snapshot(
        &self,
        snapshot_id: &str,
        expected_tree_sha256: Option<&str>,
    ) -> Result<SkillRestoreSnapshotResult, SkillError> {
        let _op_guard = match self.op_mu.lock() {
            Ok(g) => g,
            Err(p) => p.into_inner(),
        };
        let envelope = self.current_envelope();
        let client_env = self.effective_env(&envelope);
        let projects = self.project_bindings(&envelope);
        let out = restore_stored(
            &client_env,
            Some(&self.snapshot_dir),
            snapshot_id,
            &RestoreSnapshotOptions {
                skip_pre_restore_backup: false,
                expected_tree_sha256: expected_tree_sha256.map(str::to_owned),
                projects,
            },
        )?;
        // 同步更新所有权账本：若恢复移除了目标路径，则清理对应账本记录。
        if out.removed_target {
            if let Ok(mut ledger) = OwnershipLedger::load(&self.ownership_path) {
                let target_p = Path::new(&out.target_path);
                if let (Some(parent), Some(name)) =
                    (target_p.parent(), target_p.file_name().and_then(|n| n.to_str()))
                {
                    let ckey = canonical_target_key(parent, name);
                    if ledger.entries.remove(&ckey).is_some() {
                        if let Err(err) = ledger.save(&self.ownership_path) {
                            tracing::warn!(error = %err, "快照恢复后保存所有权账本失败");
                        }
                    }
                }
            }
        }
        Ok(SkillRestoreSnapshotResult {
            ok: true,
            restored_id: out.restored_id,
            skill_slug: Some(out.skill_name),
            target_path: out.target_path,
            pre_restore_snapshot_id: out.pre_restore_snapshot_id,
            removed_target: out.removed_target,
            already_matched: out.already_matched,
            restored_tree_sha256: out.restored_tree_sha256,
            error: None,
        })
    }
}

fn central_bundle_index_path(data_dir: &Path) -> PathBuf {
    data_dir.join("central_bundles.json")
}

fn load_central_bundle_index(data_dir: &Path) -> BTreeMap<String, String> {
    fs::read(central_bundle_index_path(data_dir))
        .ok()
        .and_then(|raw| serde_json::from_slice(&raw).ok())
        .unwrap_or_default()
}

fn save_central_bundle_index(data_dir: &Path, map: &BTreeMap<String, String>) {
    if let Ok(mut bytes) = serde_json::to_vec_pretty(map) {
        bytes.push(b'\n');
        if let Err(err) = sys::fs_atomic::write_atomic(&central_bundle_index_path(data_dir), &bytes)
        {
            tracing::warn!(error = %err, "保存中心技能归档哈希索引失败");
        }
    }
}

fn read_bounded_skill_file_in_dir(
    skill_dir: &Path,
    slug: &str,
    relative_path: &str,
    max_bytes: usize,
) -> Result<SkillReadFileResult, SkillError> {
    let rel_trimmed = relative_path.trim();
    let rel_path = if rel_trimmed.is_empty() {
        SKILL_MARKDOWN_FILENAME
    } else {
        rel_trimmed
    };
    if rel_path.contains('\0')
        || Path::new(rel_path).is_absolute()
        || rel_path.starts_with('/')
        || rel_path.starts_with('\\')
    {
        return Err(SkillError::ArchiveUnsafe(format!(
            "非法相对文件路径: {rel_path:?}"
        )));
    }
    let norm_rel = rel_path.replace('\\', "/");
    if norm_rel.split('/').any(|seg| seg == "..") {
        return Err(SkillError::ArchiveUnsafe(format!(
            "相对文件路径包含越界穿越: {rel_path:?}"
        )));
    }

    let full_path = skill_dir.join(&norm_rel);
    let _ = validate_contained_path(skill_dir, &full_path)?;

    let eff_max = if max_bytes == 0 || max_bytes > SKILL_READ_FILE_MAX_BYTES {
        SKILL_READ_FILE_MAX_BYTES
    } else {
        max_bytes
    };

    let mut file = File::open(&full_path).map_err(|err| {
        if err.kind() == std::io::ErrorKind::NotFound {
            SkillError::NotFound(format!("技能文件不存在: {slug}/{norm_rel}"))
        } else {
            SkillError::Io(err)
        }
    })?;
    let st = file.metadata()?;
    if st.is_dir() {
        return Err(SkillError::InvalidSpec(format!("{norm_rel:?} 是目录")));
    }

    let limit_u64 = u64::try_from(eff_max).unwrap_or(u64::MAX);
    let mut buf = Vec::new();
    (&mut file)
        .take(limit_u64.saturating_add(1))
        .read_to_end(&mut buf)?;
    let truncated = buf.len() > eff_max;
    if truncated {
        buf.truncate(eff_max);
    }

    let file_sha = if st.len() <= SKILL_READ_FILE_MAX_HASH_BYTES {
        let mut hasher = Sha256::new();
        hasher.update(&buf);
        if truncated {
            let mut rest = Vec::new();
            if (&mut file)
                .take(SKILL_READ_FILE_MAX_HASH_BYTES)
                .read_to_end(&mut rest)
                .is_ok()
            {
                hasher.update(&rest);
            }
        }
        Some(hex::encode(hasher.finalize()))
    } else {
        None
    };

    let mut is_binary = buf.contains(&0_u8);
    if !is_binary && truncated {
        for _ in 0..3 {
            if std::str::from_utf8(&buf).is_ok() || buf.is_empty() {
                break;
            }
            let _ = buf.pop();
        }
    }
    if !is_binary && std::str::from_utf8(&buf).is_err() {
        is_binary = true;
    }

    let (content, read_bytes) = if !is_binary {
        let s = String::from_utf8_lossy(&buf).into_owned();
        let len = s.len();
        (Some(s), len)
    } else {
        (None, 0)
    };

    Ok(SkillReadFileResult {
        ok: true,
        skill_id: None,
        skill_slug: Some(slug.to_owned()),
        relative_path: norm_rel,
        content,
        total_bytes: i64::try_from(st.len()).unwrap_or(i64::MAX),
        read_bytes,
        truncated,
        binary: is_binary,
        sha256: file_sha,
        error: None,
    })
}

// ---- 分配矩阵解析与通用共享目录合并优化 ----

fn resolve_machine_assignments(
    all: &[SkillAssignment],
    machine_id: &str,
) -> Vec<SkillAssignment> {
    struct Keyed {
        assignment: SkillAssignment,
        specific: bool,
    }
    let mut merged: BTreeMap<String, Keyed> = BTreeMap::new();
    for a in all {
        let mid = a.machine_id.as_deref().unwrap_or("").trim();
        let is_wildcard = mid.is_empty() || mid == "*";
        if !is_wildcard && mid != machine_id {
            continue;
        }
        let cid = resolve_client_id(&a.client_id)
            .unwrap_or_else(|| a.client_id.trim().to_ascii_lowercase());
        let tk = a.target_key.as_deref().unwrap_or("").trim().to_owned();
        let pid = a.project_id.as_deref().unwrap_or("").trim().to_owned();
        let mut cloned = a.clone();
        cloned.client_id = cid.clone();
        cloned.target_key = (!tk.is_empty()).then_some(tk.clone());
        cloned.project_id = (!pid.is_empty()).then_some(pid.clone());

        let scope_key = match a.scope {
            SkillScope::Global => "global",
            SkillScope::DeviceLocal => "device_local",
            SkillScope::Project => "project",
        };
        let key = format!("{}\0{cid}\0{tk}\0{scope_key}\0{pid}", a.skill_id);
        let replace = match merged.get(&key) {
            None => true,
            Some(prev) => {
                (!prev.specific && !is_wildcard)
                    || (prev.specific == !is_wildcard
                        && a.updated_at_ms.unwrap_or(0) >= prev.assignment.updated_at_ms.unwrap_or(0))
            }
        };
        if replace {
            merged.insert(
                key,
                Keyed {
                    assignment: cloned,
                    specific: !is_wildcard,
                },
            );
        }
    }
    merged.into_values().map(|k| k.assignment).collect()
}

fn match_assignment_targets(
    a: &SkillAssignment,
    all: &[SkillTargetRoot],
    settings: &SkillSettings,
    client_env: &SkillEnv,
) -> Vec<SkillTargetRoot> {
    if a.client_id == "universal" {
        if !settings.sync_universal_global_dir || a.scope == SkillScope::Project {
            return Vec::new();
        }
        return all
            .iter()
            .find(|t| {
                t.universal
                    && t.scope == TargetScope::Global
                    && t.origin == SkillClientEnv::Native
            })
            .cloned()
            .into_iter()
            .collect();
    }

    let want_tk = a.target_key.as_deref().unwrap_or("").trim();

    // 通用共享目录合并优化：当开启 sync_universal_global_dir 且代理读取 ~/.agents/skills 且非强制 copy 时，
    // 合并投影至单份 ~/.agents/skills/<slug> 并按各代理 ref_id 记账，避免多处重复软链。
    if a.scope != SkillScope::Project && want_tk.is_empty() && settings.sync_universal_global_dir {
        if let Some(spec) = lookup_spec(client_env, &a.client_id) {
            if spec.reads_universal_global && spec.default_deploy_mode != SkillDeployMode::Copy {
                if let Some(uni) = all.iter().find(|t| {
                    t.client_id == a.client_id
                        && t.universal
                        && t.scope == TargetScope::Global
                        && t.origin == SkillClientEnv::Native
                }) {
                    return vec![uni.clone()];
                }
            }
        }
    }

    let mut out = Vec::new();
    for t in all {
        if t.client_id != a.client_id {
            continue;
        }
        if a.scope == SkillScope::Project {
            if t.scope != TargetScope::Project || t.project_id != a.project_id {
                continue;
            }
            if !want_tk.is_empty() {
                if skill_target_key(t) == want_tk {
                    out.push(t.clone());
                }
            } else if t.primary {
                out.push(t.clone());
            }
            continue;
        }

        if t.scope != TargetScope::Global {
            continue;
        }
        let tk = skill_target_key(t);
        if !want_tk.is_empty() {
            if tk == want_tk {
                out.push(t.clone());
            }
            continue;
        }
        if t.primary && matches!(t.origin, SkillClientEnv::Native | SkillClientEnv::Custom) {
            out.push(t.clone());
        }
    }
    out
}

fn managed_clients_for_machine(
    envelope: &SkillConfigSyncEnvelope,
    machine_id: &str,
) -> HashSet<String> {
    let mut out = HashSet::new();
    let mut add_list = |list: &[String]| {
        for raw in list {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            let cid = resolve_client_id(trimmed).unwrap_or_else(|| trimmed.to_ascii_lowercase());
            out.insert(cid);
        }
    };
    if let Some(list) = envelope.settings.managed_clients.get(machine_id.trim()) {
        add_list(list);
    }
    if let Some(list) = envelope.settings.managed_clients.get("*") {
        add_list(list);
    }
    out
}

fn is_client_managed(
    client_id: &str,
    managed_set: &HashSet<String>,
    settings: &SkillSettings,
) -> bool {
    let trimmed = client_id.trim();
    if trimmed.is_empty() {
        return false;
    }
    if trimmed.eq_ignore_ascii_case("universal") {
        return settings.sync_universal_global_dir;
    }
    let cid = resolve_client_id(trimmed).unwrap_or_else(|| trimmed.to_ascii_lowercase());
    managed_set.contains(&cid)
}

fn collect_relevant_peer_clients(
    targets: &[SkillTargetRoot],
    managed_set: &HashSet<String>,
) -> HashSet<String> {
    let mut out = managed_set.clone();
    for t in targets {
        if t.installed {
            out.insert(t.client_id.clone());
        }
    }
    out
}

fn filter_peer_clients(
    peers: &[String],
    self_client_id: &str,
    relevant: &HashSet<String>,
) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen: HashSet<&str> = HashSet::new();
    for p in peers {
        if p.is_empty() || p == self_client_id || !seen.insert(p.as_str()) {
            continue;
        }
        if !relevant.is_empty() && !relevant.contains(p.as_str()) {
            continue;
        }
        out.push(p.clone());
    }
    out.sort();
    out
}

fn resolve_effective_deploy_mode(
    spec: &SkillClientSpec,
    tgt: &SkillTargetRoot,
    rec: &SkillRecord,
    a: &SkillAssignment,
    settings: &SkillSettings,
) -> SkillDeployMode {
    if tgt.cross_boundary {
        return SkillDeployMode::Copy;
    }
    let override_mode = a
        .deploy_mode
        .filter(|&m| m != SkillDeployMode::Auto && m != SkillDeployMode::External)
        .or_else(|| {
            rec.deploy_mode
                .filter(|&m| m != SkillDeployMode::Auto && m != SkillDeployMode::External)
        })
        .or_else(|| {
            settings
                .agent_deploy_modes
                .get(&tgt.client_id)
                .copied()
                .filter(|&m| m != SkillDeployMode::Auto && m != SkillDeployMode::External)
        });
    let eff = effective_deploy_mode(spec, tgt.scope, tgt.cross_boundary, override_mode);
    if eff == SkillDeployMode::Auto
        && settings.default_deploy_mode != SkillDeployMode::Auto
        && settings.default_deploy_mode != SkillDeployMode::External
    {
        return settings.default_deploy_mode;
    }
    eff
}

pub fn skill_target_key(t: &SkillTargetRoot) -> String {
    match t.origin {
        SkillClientEnv::Orca => format!("orca:{}", t.account_id.as_deref().unwrap_or("")),
        SkillClientEnv::Wsl => {
            let base = format!(
                "wsl:{}/{}",
                t.wsl_distro.as_deref().unwrap_or(""),
                t.wsl_user.as_deref().unwrap_or("")
            );
            if let Some(ref acct) = t.account_id {
                if !acct.is_empty() {
                    return format!("{base}:orca:{acct}");
                }
            }
            if t.universal && !t.primary {
                format!("{base}:universal")
            } else {
                base
            }
        }
        SkillClientEnv::Project => {
            let pid = t.project_id.as_deref().unwrap_or("");
            if t.universal && !t.primary {
                format!("project:{pid}:universal")
            } else {
                format!("project:{pid}")
            }
        }
        SkillClientEnv::Native | SkillClientEnv::Custom => {
            if t.primary {
                String::new()
            } else if t.universal {
                "universal".to_owned()
            } else {
                format!("variant:{}", sanitize_key_segment(&t.label))
            }
        }
    }
}

pub fn skill_target_ref_id(t: &SkillTargetRoot) -> String {
    let tk = skill_target_key(t);
    if tk.is_empty() {
        t.client_id.clone()
    } else {
        format!("{}:{tk}", t.client_id)
    }
}

fn split_skill_ref_id(ref_id: &str) -> (String, String) {
    match ref_id.split_once(':') {
        Some((cid, tk)) => (cid.to_owned(), tk.to_owned()),
        None => (ref_id.to_owned(), String::new()),
    }
}

fn sanitize_key_segment(raw: &str) -> String {
    let mut out = String::new();
    let mut last_dash = false;
    for ch in raw.trim().to_ascii_lowercase().chars() {
        if ch.is_ascii_lowercase() || ch.is_ascii_digit() {
            out.push(ch);
            last_dash = false;
        } else if !last_dash && !out.is_empty() {
            out.push('-');
            last_dash = true;
        }
    }
    out.trim_matches('-').to_owned()
}

fn target_account_label(t: &SkillTargetRoot) -> Option<String> {
    match t.origin {
        SkillClientEnv::Orca => t.account_id.clone(),
        SkillClientEnv::Wsl => {
            let d = t.wsl_distro.as_deref().unwrap_or("");
            let u = t.wsl_user.as_deref().unwrap_or("");
            match t.account_id.as_deref().filter(|s| !s.is_empty()) {
                Some(acct) => Some(format!("{d}/{u} ({acct})")),
                None => Some(format!("{d}/{u}")),
            }
        }
        SkillClientEnv::Project => t.project_id.clone(),
        SkillClientEnv::Native | SkillClientEnv::Custom => {
            if !t.primary && !t.label.is_empty() && t.label != t.display_name {
                Some(t.label.clone())
            } else {
                None
            }
        }
    }
}

fn skill_slug_from_discovered_name(name: &str) -> String {
    let norm = name.trim().replace('\\', "/");
    let trimmed = norm.trim_matches('/');
    let base = trimmed.rsplit('/').next().unwrap_or(trimmed);
    let slug = slugify_skill_name(base);
    if !slug.is_empty() {
        slug
    } else {
        "skill".to_owned()
    }
}

fn make_stable_candidate_id(client_id: &str, target_key: &str, source_path: &str) -> String {
    let hash = sha256_hex(format!("{client_id}\0{target_key}\0{source_path}").as_bytes());
    let short = hash.get(..16).unwrap_or(&hash);
    format!("cand_{short}")
}
