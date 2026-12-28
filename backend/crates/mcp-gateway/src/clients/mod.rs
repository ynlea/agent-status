pub mod dialects;
pub mod dsh_yaml;
pub mod jsonc;
pub mod presets;
pub mod scanner;
pub mod snapshots;
pub mod toml_edit;

use std::path::PathBuf;

use core_types::mcp::{
    McpClientApplyResult, McpClientDeleteSnapshotsResult, McpClientPreviewResult,
    McpClientRestoreResult, McpClientScanResult, McpClientSnapshot, McpClientSnapshotContent,
    McpSnapshotKind,
};

use crate::clients::dialects::{
    build_enabled_key_set, default_gateway_url, effective_server_key, merge_client_config,
    probe_config_entries, remove_gateway_entry, unified_diff, MergeOptions,
};
use crate::clients::jsonc::read_bounded_file;
use crate::clients::presets::{normalize_slash_path, resolve_whitelisted_path, ClientEnv};
use crate::clients::scanner::{scan_detailed, ScanOptions};
use crate::clients::snapshots::{
    acquire_target_file_lock, delete_snapshots, file_sha256, get_snapshot_content, list_snapshots,
    record_or_reuse_snapshot, restore_snapshot, restore_snapshot_detailed, sha256_hex,
    MAX_APPLY_CAS_ATTEMPTS,
};
use crate::naming::truncate_utf8_bytes;
use crate::redact::redact_config_text;
use crate::{McpClientDialectManager, McpGatewayError};

const DEFAULT_PREVIEW_MAX_BYTES: usize = 48 * 1024;

#[derive(Debug, Clone, Default)]
pub struct SetupRequest {
    pub client: String,
    pub target_path: Option<String>,
    pub gateway_url: String,
    pub token: String,
    pub server_key: String,
    pub archive_old_mcps: bool,
    pub archive_keys: Vec<String>,
    pub enabled_upstreams: Vec<String>,
    pub expected_sha256: Option<String>,
    pub redact_preview: bool,
    pub max_content_bytes: Option<usize>,
}

/// 16 预设客户端 / 7 配置方言（JSON / JSONC / TOML）本地配置管理器实现。
#[derive(Debug, Clone)]
pub struct LocalClientDialectManager {
    pub env: ClientEnv,
    pub snapshot_dir: PathBuf,
    pub machine_id: String,
    pub gateway_url: String,
    pub entry_token: String,
    pub enabled_upstreams: Vec<String>,
    pub project_roots: Vec<String>,
}

impl LocalClientDialectManager {
    pub fn new(
        env: ClientEnv,
        snapshot_dir: PathBuf,
        machine_id: String,
        gateway_url: String,
        entry_token: String,
    ) -> Self {
        Self {
            env,
            snapshot_dir,
            machine_id,
            gateway_url: if gateway_url.trim().is_empty() {
                default_gateway_url()
            } else {
                gateway_url
            },
            entry_token,
            enabled_upstreams: Vec::new(),
            project_roots: Vec::new(),
        }
    }

    pub fn preview_with_request(
        &self,
        req: &SetupRequest,
    ) -> Result<McpClientPreviewResult, McpGatewayError> {
        let (spec, target_path) =
            resolve_whitelisted_path(&req.client, req.target_path.as_deref(), &self.env)?;
        let _lock = acquire_target_file_lock(&target_path)?;

        let sk = effective_server_key(&req.server_key);
        let gw_url = if req.gateway_url.trim().is_empty() {
            self.gateway_url.clone()
        } else {
            req.gateway_url.trim().to_owned()
        };

        let existing_opt = read_bounded_file(&target_path)?;
        let (existing_bytes, exists) = match existing_opt {
            Some(b) => (b, true),
            None => (Vec::new(), false),
        };

        let enabled_set = build_enabled_key_set(&req.enabled_upstreams);
        let (configured, reusable) =
            probe_config_entries(spec, &existing_bytes, &sk, &gw_url, &enabled_set);
        let archive_keys = resolve_archive_keys(req, &reusable);

        let merge_res = merge_client_config(
            spec,
            &existing_bytes,
            exists,
            &MergeOptions {
                mcp_url: gw_url,
                token: req.token.clone(),
                server_key: sk,
                archive_upstreams: archive_keys,
            },
        )?;

        let mut before_text = String::from_utf8_lossy(&existing_bytes).into_owned();
        let mut after_text = String::from_utf8_lossy(&merge_res.next_bytes).into_owned();
        if req.redact_preview {
            before_text = redact_config_text(&before_text);
            after_text = redact_config_text(&after_text);
        }
        let norm_target = normalize_slash_path(&target_path);
        let mut diff_text = unified_diff(&norm_target, &norm_target, &before_text, &after_text);

        let max_bytes = req.max_content_bytes.unwrap_or(DEFAULT_PREVIEW_MAX_BYTES);
        let mut truncated = false;
        if max_bytes > 0 {
            let (b_cut, t1) = truncate_utf8_bytes(&before_text, max_bytes);
            let (a_cut, t2) = truncate_utf8_bytes(&after_text, max_bytes);
            let (d_cut, t3) = truncate_utf8_bytes(&diff_text, max_bytes);
            before_text = b_cut.to_owned();
            after_text = a_cut.to_owned();
            diff_text = d_cut.to_owned();
            truncated = t1 || t2 || t3;
        }

        Ok(McpClientPreviewResult {
            ok: true,
            client: spec.id.to_owned(),
            target_path: norm_target,
            server_key: merge_res.server_key,
            file_exists: exists,
            configured,
            up_to_date: merge_res.unchanged,
            reusable_old_mcps: reusable,
            current_content: Some(before_text),
            proposed_content: Some(after_text),
            diff_text: Some(diff_text),
            truncated,
        })
    }

    pub fn apply_with_request(
        &self,
        req: &SetupRequest,
    ) -> Result<McpClientApplyResult, McpGatewayError> {
        let (spec, target_path) =
            resolve_whitelisted_path(&req.client, req.target_path.as_deref(), &self.env)?;
        let _lock = acquire_target_file_lock(&target_path)?;

        let sk = effective_server_key(&req.server_key);
        let gw_url = if req.gateway_url.trim().is_empty() {
            self.gateway_url.clone()
        } else {
            req.gateway_url.trim().to_owned()
        };
        let enabled_set = build_enabled_key_set(&req.enabled_upstreams);

        for attempt in 0..MAX_APPLY_CAS_ATTEMPTS {
            let existing_opt = read_bounded_file(&target_path)?;
            let (existing_bytes, exists) = match existing_opt {
                Some(b) => (b, true),
                None => (Vec::new(), false),
            };
            let expected_hash = exists.then(|| sha256_hex(&existing_bytes));

            if attempt == 0 {
                if let Some(exp) = req
                    .expected_sha256
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    let cur = expected_hash.as_deref().unwrap_or("");
                    if !cur.eq_ignore_ascii_case(exp) {
                        return Err(McpGatewayError::SnapshotCasMismatch(format!(
                            "expected sha256 {exp:?}, got {cur:?}"
                        )));
                    }
                }
            }

            let (_, reusable) =
                probe_config_entries(spec, &existing_bytes, &sk, &gw_url, &enabled_set);
            let archive_keys = resolve_archive_keys(req, &reusable);

            let merge_res = merge_client_config(
                spec,
                &existing_bytes,
                exists,
                &MergeOptions {
                    mcp_url: gw_url.clone(),
                    token: req.token.clone(),
                    server_key: sk.clone(),
                    archive_upstreams: archive_keys,
                },
            )?;

            if merge_res.unchanged {
                return Ok(McpClientApplyResult {
                    ok: true,
                    client: spec.id.to_owned(),
                    target_path: normalize_slash_path(&target_path),
                    server_key: merge_res.server_key,
                    configured: true,
                    unchanged: true,
                    archived_upstreams: Vec::new(),
                    snapshot: None,
                });
            }

            // CAS 检查 #1（记录快照前）
            let check1 = file_sha256(&target_path)?;
            if check1 != expected_hash {
                continue;
            }

            let (snap, _) = record_or_reuse_snapshot(
                &self.env,
                &self.snapshot_dir,
                spec.id,
                &target_path,
                &existing_bytes,
                exists,
                &merge_res.server_key,
                &merge_res.archived_upstreams,
                McpSnapshotKind::Apply,
            )?;

            // CAS 检查 #2（原子写盘前）
            let check2 = file_sha256(&target_path)?;
            if check2 != expected_hash {
                continue;
            }

            sys::fs_atomic::write_atomic(&target_path, &merge_res.next_bytes)?;
            return Ok(McpClientApplyResult {
                ok: true,
                client: spec.id.to_owned(),
                target_path: normalize_slash_path(&target_path),
                server_key: merge_res.server_key,
                configured: true,
                unchanged: false,
                archived_upstreams: merge_res.archived_upstreams,
                snapshot: Some(snap),
            });
        }

        Err(McpGatewayError::SnapshotCasMismatch(format!(
            "target file changed concurrently after {MAX_APPLY_CAS_ATTEMPTS} attempts"
        )))
    }

    pub fn unapply_client(
        &self,
        client_id: &str,
        target_path: Option<&str>,
        server_key: &str,
    ) -> Result<McpClientApplyResult, McpGatewayError> {
        let (spec, resolved_path) = resolve_whitelisted_path(client_id, target_path, &self.env)?;
        let _lock = acquire_target_file_lock(&resolved_path)?;
        let sk = effective_server_key(server_key);

        let Some(existing_bytes) = read_bounded_file(&resolved_path)? else {
            return Ok(McpClientApplyResult {
                ok: true,
                client: spec.id.to_owned(),
                target_path: normalize_slash_path(&resolved_path),
                server_key: sk,
                configured: false,
                unchanged: true,
                archived_upstreams: Vec::new(),
                snapshot: None,
            });
        };

        let (next_bytes, changed, empty_doc) = remove_gateway_entry(spec, &existing_bytes, &sk)?;
        if !changed {
            return Ok(McpClientApplyResult {
                ok: true,
                client: spec.id.to_owned(),
                target_path: normalize_slash_path(&resolved_path),
                server_key: sk,
                configured: false,
                unchanged: true,
                archived_upstreams: Vec::new(),
                snapshot: None,
            });
        }

        let (snap, _) = record_or_reuse_snapshot(
            &self.env,
            &self.snapshot_dir,
            spec.id,
            &resolved_path,
            &existing_bytes,
            true,
            &sk,
            &[],
            McpSnapshotKind::Remove,
        )?;

        if empty_doc {
            let real = sys::fs_atomic::resolve_atomic_target(&resolved_path)?;
            if let Err(err) = std::fs::remove_file(&real) {
                if err.kind() != std::io::ErrorKind::NotFound {
                    return Err(McpGatewayError::Io(err));
                }
            }
        } else {
            sys::fs_atomic::write_atomic(&resolved_path, &next_bytes)?;
        }

        Ok(McpClientApplyResult {
            ok: true,
            client: spec.id.to_owned(),
            target_path: normalize_slash_path(&resolved_path),
            server_key: sk,
            configured: false,
            unchanged: false,
            archived_upstreams: Vec::new(),
            snapshot: Some(snap),
        })
    }
    pub fn get_snapshot(
        &self,
        snapshot_id: &str,
    ) -> Result<McpClientSnapshotContent, McpGatewayError> {
        get_snapshot_content(&self.env, &self.snapshot_dir, snapshot_id)
    }

    pub fn restore_snapshot_detailed(
        &self,
        snapshot_id: &str,
        expected_sha256: Option<&str>,
    ) -> Result<McpClientRestoreResult, McpGatewayError> {
        restore_snapshot_detailed(&self.env, &self.snapshot_dir, snapshot_id, expected_sha256)
    }

    pub fn delete_snapshots(
        &self,
        snapshot_id: Option<&str>,
        client_id: Option<&str>,
        keep_latest: Option<usize>,
    ) -> Result<McpClientDeleteSnapshotsResult, McpGatewayError> {
        delete_snapshots(&self.snapshot_dir, snapshot_id, client_id, keep_latest)
    }
}

fn resolve_archive_keys(req: &SetupRequest, reusable: &[String]) -> Vec<String> {
    if !req.archive_keys.is_empty() {
        return req.archive_keys.clone();
    }
    if req.archive_old_mcps {
        return reusable.to_vec();
    }
    Vec::new()
}

impl McpClientDialectManager for LocalClientDialectManager {
    fn scan_clients(
        &self,
        include_candidates: bool,
    ) -> Result<McpClientScanResult, McpGatewayError> {
        let report = scan_detailed(
            &self.env,
            &ScanOptions {
                machine_id: self.machine_id.clone(),
                gateway_url: self.gateway_url.clone(),
                server_key: String::new(),
                include_user_files: true,
                include_candidates,
                project_roots: self.project_roots.clone(),
                enabled_upstreams: self.enabled_upstreams.clone(),
                existing_global_ids: foldhash::HashSet::default(),
                existing_device_ids: foldhash::HashSet::default(),
            },
        )?;
        Ok(report.result)
    }

    fn preview_client(
        &self,
        client_id: &str,
        target_path: Option<&str>,
        server_key: &str,
    ) -> Result<McpClientPreviewResult, McpGatewayError> {
        self.preview_with_request(&SetupRequest {
            client: client_id.to_owned(),
            target_path: target_path.map(str::to_owned),
            gateway_url: self.gateway_url.clone(),
            token: self.entry_token.clone(),
            server_key: server_key.to_owned(),
            archive_old_mcps: false,
            archive_keys: Vec::new(),
            enabled_upstreams: self.enabled_upstreams.clone(),
            expected_sha256: None,
            redact_preview: true,
            max_content_bytes: None,
        })
    }

    fn apply_client(
        &self,
        client_id: &str,
        target_path: Option<&str>,
        server_key: &str,
        archive_old: bool,
    ) -> Result<McpClientApplyResult, McpGatewayError> {
        self.apply_with_request(&SetupRequest {
            client: client_id.to_owned(),
            target_path: target_path.map(str::to_owned),
            gateway_url: self.gateway_url.clone(),
            token: self.entry_token.clone(),
            server_key: server_key.to_owned(),
            archive_old_mcps: archive_old,
            archive_keys: Vec::new(),
            enabled_upstreams: self.enabled_upstreams.clone(),
            expected_sha256: None,
            redact_preview: true,
            max_content_bytes: None,
        })
    }

    fn list_snapshots(
        &self,
        client_id: Option<&str>,
    ) -> Result<Vec<McpClientSnapshot>, McpGatewayError> {
        list_snapshots(&self.env, &self.snapshot_dir, client_id)
    }

    fn get_snapshot(
        &self,
        snapshot_id: &str,
    ) -> Result<McpClientSnapshotContent, McpGatewayError> {
        get_snapshot_content(&self.env, &self.snapshot_dir, snapshot_id)
    }

    fn restore_snapshot(
        &self,
        snapshot_id: &str,
        expected_sha256: Option<&str>,
    ) -> Result<(), McpGatewayError> {
        restore_snapshot(&self.env, &self.snapshot_dir, snapshot_id, expected_sha256)
    }

    fn delete_snapshots(
        &self,
        snapshot_id: Option<&str>,
        client_id: Option<&str>,
        keep_latest: Option<usize>,
    ) -> Result<McpClientDeleteSnapshotsResult, McpGatewayError> {
        delete_snapshots(&self.snapshot_dir, snapshot_id, client_id, keep_latest)
    }

    fn unapply_client(
        &self,
        client_id: &str,
        target_path: Option<&str>,
        server_key: &str,
    ) -> Result<McpClientApplyResult, McpGatewayError> {
        LocalClientDialectManager::unapply_client(self, client_id, target_path, server_key)
    }
}
