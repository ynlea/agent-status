use std::fs;
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

use core_types::mcp::{
    McpClientDeleteSnapshotsResult, McpClientRestoreResult, McpClientSnapshot,
    McpClientSnapshotContent, McpSnapshotKind,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rand::rngs::OsRng;
use rand::RngCore;
use sha2::{Digest, Sha256};

use crate::clients::dialects::{effective_server_key, remove_gateway_entry};
use crate::clients::jsonc::{is_regular_file, read_bounded_file};
use crate::clients::presets::{
    has_parent_traversal, normalize_compare_path, normalize_slash_path, resolve_whitelisted_path,
    ClientEnv, ClientSpec,
};
use crate::tokens::{now_epoch_ms, resolve_preset_client_id};
use crate::McpGatewayError;

pub const MAX_SNAPSHOTS_PER_TARGET: usize = 10;
pub const MAX_APPLY_CAS_ATTEMPTS: usize = 3;
pub const FILE_LOCK_TIMEOUT: Duration = Duration::from_secs(5);

static SNAPSHOT_INDEX_MU: Mutex<()> = Mutex::new(());

pub fn sha256_hex(data: &[u8]) -> String {
    hex::encode(Sha256::digest(data))
}

pub fn file_sha256(path: &Path) -> Result<Option<String>, McpGatewayError> {
    match read_bounded_file(path)? {
        Some(bytes) => Ok(Some(sha256_hex(&bytes))),
        None => Ok(None),
    }
}

/// 获取目标配置文件对应的跨进程排他锁（`<resolved>.qingya.lock`）。
pub fn acquire_target_file_lock(target_path: &Path) -> Result<sys::file_lock::FileLock, McpGatewayError> {
    let resolved = sys::fs_atomic::resolve_atomic_target(target_path)?;
    let mut lock_os = resolved.into_os_string();
    lock_os.push(".qingya.lock");
    let lock_path = PathBuf::from(lock_os);
    Ok(sys::file_lock::FileLock::acquire_exclusive(
        &lock_path,
        FILE_LOCK_TIMEOUT,
    )?)
}

fn snapshot_index_path(snapshot_dir: &Path) -> PathBuf {
    snapshot_dir.join("index.json")
}

fn snapshot_target_key(client: &str, target_path: &str, is_windows: bool) -> String {
    let canon = resolve_preset_client_id(client)
        .map(str::to_owned)
        .unwrap_or_else(|| client.trim().to_ascii_lowercase());
    format!("{canon}\0{}", normalize_compare_path(target_path, is_windows))
}

/// 校验快照备份相对路径严格位于 `snapshot_dir` 内，阻断路径穿越与符号链接逃逸。
pub fn resolve_safe_backup_path(
    snapshot_dir: &Path,
    rel_path: &str,
) -> Result<PathBuf, McpGatewayError> {
    let rel = rel_path.trim();
    if rel.is_empty() || rel.contains('\0') {
        return Err(McpGatewayError::ClientConfig(String::from(
            "unsafe backup file path: empty or NUL byte",
        )));
    }
    if rel.starts_with('/') || rel.starts_with('\\') || has_parent_traversal(rel) {
        return Err(McpGatewayError::ClientConfig(format!(
            "unsafe backup file path: {rel:?}"
        )));
    }
    let bytes = rel.as_bytes();
    if bytes.len() >= 2
        && bytes.first().copied().is_some_and(|b| b.is_ascii_alphabetic())
        && bytes.get(1) == Some(&b':')
    {
        return Err(McpGatewayError::ClientConfig(format!(
            "unsafe backup file path drive prefix: {rel:?}"
        )));
    }

    let mut clean_rel = PathBuf::new();
    for comp in Path::new(&rel.replace('\\', "/")).components() {
        match comp {
            Component::Normal(seg) => clean_rel.push(seg),
            _ => {
                return Err(McpGatewayError::ClientConfig(format!(
                    "unsafe backup file component in {rel:?}"
                )));
            }
        }
    }

    let candidate = snapshot_dir.join(&clean_rel);
    if let (Ok(real_root), Ok(real_cand)) =
        (fs::canonicalize(snapshot_dir), fs::canonicalize(&candidate))
    {
        if !real_cand.starts_with(&real_root) || real_cand == real_root {
            return Err(McpGatewayError::ClientConfig(format!(
                "backup symlink escapes snapshot root: {rel:?}"
            )));
        }
    }
    Ok(candidate)
}

fn load_snapshot_index_locked(snapshot_dir: &Path) -> Result<Vec<McpClientSnapshot>, McpGatewayError> {
    let idx_path = snapshot_index_path(snapshot_dir);
    let Some(data) = read_bounded_file(&idx_path)? else {
        return Ok(Vec::new());
    };
    if data.iter().all(|b| b.is_ascii_whitespace()) {
        return Ok(Vec::new());
    }
    serde_json::from_slice(&data).map_err(|err| {
        McpGatewayError::ClientConfig(format!(
            "corrupted snapshot index {}: {err}",
            idx_path.display()
        ))
    })
}

fn save_snapshot_index_locked(
    snapshot_dir: &Path,
    items: &[McpClientSnapshot],
) -> Result<(), McpGatewayError> {
    let mut encoded = serde_json::to_vec_pretty(items).map_err(|err| {
        McpGatewayError::ClientConfig(format!("encode snapshot index: {err}"))
    })?;
    encoded.push(b'\n');
    sys::fs_atomic::write_atomic_mode(&snapshot_index_path(snapshot_dir), &encoded, 0o600)?;
    Ok(())
}

fn cleanup_unreferenced_backups(
    snapshot_dir: &Path,
    remaining: &[McpClientSnapshot],
    candidates: &[String],
) {
    if candidates.is_empty() {
        return;
    }
    let mut ref_count: HashMap<&str, usize> = HashMap::with_capacity(remaining.len());
    for snap in remaining {
        if let Some(ref bf) = snap.backup_file {
            *ref_count.entry(bf.as_str()).or_insert(0) += 1;
        }
    }
    let mut visited: HashSet<&str> = HashSet::with_capacity(candidates.len());
    for rel in candidates {
        if !visited.insert(rel.as_str()) {
            continue;
        }
        if ref_count.get(rel.as_str()).copied().unwrap_or(0) > 0 {
            continue;
        }
        if let Ok(full) = resolve_safe_backup_path(snapshot_dir, rel) {
            if let Err(_err) = fs::remove_file(full) {
                // 备份文件可能已被清理
            }
        }
    }
}

/// 记录目标配置快照；若同目标已存在完全一致的内容哈希则直接复用，并按每目标最多 10 份滚动淘汰。
#[expect(
    clippy::too_many_arguments,
    reason = "快照记录需要环境、目录、目标路径、写入前内容与元信息"
)]
pub fn record_or_reuse_snapshot(
    env: &ClientEnv,
    snapshot_dir: &Path,
    client_id: &str,
    target_path: &Path,
    existing_bytes: &[u8],
    existed_before: bool,
    server_key: &str,
    archived_upstreams: &[String],
    kind: McpSnapshotKind,
) -> Result<(McpClientSnapshot, bool), McpGatewayError> {
    let canon_client = resolve_preset_client_id(client_id)
        .map(str::to_owned)
        .unwrap_or_else(|| client_id.trim().to_ascii_lowercase());
    let norm_target = normalize_slash_path(target_path);
    let target_key = snapshot_target_key(&canon_client, &norm_target, env.is_windows);
    let hash_before = existed_before.then(|| sha256_hex(existing_bytes));

    let _idx_guard = SNAPSHOT_INDEX_MU
        .lock()
        .map_err(|_| McpGatewayError::ClientConfig(String::from("snapshot index lock poisoned")))?;

    let mut items = load_snapshot_index_locked(snapshot_dir)?;

    // 逆序检索相同目标下内容哈希一致的快照直接复用，防止反复回滚造成备份膨胀。
    for snap in items.iter().rev() {
        if snapshot_target_key(&snap.client, &snap.target_path, env.is_windows) != target_key {
            continue;
        }
        if !existed_before {
            if !snap.existed_before {
                return Ok((snap.clone(), true));
            }
            continue;
        }
        if snap.existed_before && snap.sha256_before == hash_before {
            if let Some(ref bf) = snap.backup_file {
                if let Ok(full) = resolve_safe_backup_path(snapshot_dir, bf) {
                    if is_regular_file(&full) {
                        return Ok((snap.clone(), true));
                    }
                }
            }
        }
    }

    let now_ms = now_epoch_ms();
    let mut rnd = [0_u8; 4];
    OsRng.fill_bytes(&mut rnd);
    let rand_hex = hex::encode(rnd);
    let stamp = chrono::Utc::now().format("%Y%m%dT%H%M%S%.3fZ").to_string();

    let mut snap = McpClientSnapshot {
        id: format!("{canon_client}-{stamp}-{rand_hex}"),
        client: canon_client.clone(),
        target_path: norm_target,
        backup_file: None,
        existed_before,
        sha256_before: hash_before,
        created_at_ms: now_ms,
        archived_upstreams: archived_upstreams.to_vec(),
        server_key: effective_server_key(server_key),
        kind,
        matches_current: false,
    };

    if existed_before {
        let rel_backup = format!("{canon_client}/{stamp}-{rand_hex}.bak");
        let full_backup = resolve_safe_backup_path(snapshot_dir, &rel_backup)?;
        sys::fs_atomic::write_atomic_mode(&full_backup, existing_bytes, 0o600)?;
        snap.backup_file = Some(rel_backup);
    }

    items.push(snap.clone());

    let mut matching_idx: Vec<usize> = items
        .iter()
        .enumerate()
        .filter(|(_, s)| {
            snapshot_target_key(&s.client, &s.target_path, env.is_windows) == target_key
        })
        .map(|(i, _)| i)
        .collect();

    let mut evicted_files = Vec::new();
    if matching_idx.len() > MAX_SNAPSHOTS_PER_TARGET {
        matching_idx.sort_unstable_by(|&a, &b| {
            let ta = items.get(a).map_or(0, |s| s.created_at_ms);
            let tb = items.get(b).map_or(0, |s| s.created_at_ms);
            tb.cmp(&ta).then_with(|| b.cmp(&a))
        });
        let mut evict_set: HashSet<usize> = HashSet::new();
        for &idx in matching_idx.iter().skip(MAX_SNAPSHOTS_PER_TARGET) {
            evict_set.insert(idx);
            if let Some(bf) = items.get(idx).and_then(|s| s.backup_file.clone()) {
                evicted_files.push(bf);
            }
        }
        items = items
            .into_iter()
            .enumerate()
            .filter(|(i, _)| !evict_set.contains(i))
            .map(|(_, s)| s)
            .collect();
    }

    save_snapshot_index_locked(snapshot_dir, &items)?;
    cleanup_unreferenced_backups(snapshot_dir, &items, &evicted_files);
    Ok((snap, false))
}

pub fn list_snapshots(
    env: &ClientEnv,
    snapshot_dir: &Path,
    client_id: Option<&str>,
) -> Result<Vec<McpClientSnapshot>, McpGatewayError> {
    let filter_client = client_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|raw| {
            resolve_preset_client_id(raw)
                .map(str::to_owned)
                .unwrap_or_else(|| raw.to_ascii_lowercase())
        });

    let items = {
        let _idx_guard = SNAPSHOT_INDEX_MU.lock().map_err(|_| {
            McpGatewayError::ClientConfig(String::from("snapshot index lock poisoned"))
        })?;
        load_snapshot_index_locked(snapshot_dir)?
    };

    let mut out = Vec::with_capacity(items.len());
    for mut s in items {
        if let Some(ref filter) = filter_client {
            if s.client != *filter {
                continue;
            }
        }
        s.matches_current = compute_snapshot_matches_current(env, &s);
        out.push(s);
    }
    out.sort_by_key(|a| std::cmp::Reverse(a.created_at_ms));
    Ok(out)
}

fn find_snapshot_by_id(
    snapshot_dir: &Path,
    snapshot_id: &str,
) -> Result<McpClientSnapshot, McpGatewayError> {
    let id = snapshot_id.trim();
    if id.is_empty() {
        return Err(McpGatewayError::ClientConfig(String::from(
            "client config snapshot not found: empty id",
        )));
    }
    let items = {
        let _idx_guard = SNAPSHOT_INDEX_MU.lock().map_err(|_| {
            McpGatewayError::ClientConfig(String::from("snapshot index lock poisoned"))
        })?;
        load_snapshot_index_locked(snapshot_dir)?
    };
    items.into_iter().find(|s| s.id == id).ok_or_else(|| {
        McpGatewayError::ClientConfig(format!("client config snapshot not found: {id}"))
    })
}

fn compute_snapshot_matches_current(env: &ClientEnv, snap: &McpClientSnapshot) -> bool {
    let Ok((spec, target_path)) =
        resolve_whitelisted_path(&snap.client, Some(&snap.target_path), env)
    else {
        return false;
    };
    let Ok(cur_opt) = read_bounded_file(&target_path) else {
        return false;
    };
    if snap.existed_before {
        let Some(cur_bytes) = cur_opt else {
            return false;
        };
        return snap.sha256_before.as_deref() == Some(sha256_hex(&cur_bytes).as_str());
    }
    let Some(cur_bytes) = cur_opt else {
        return true;
    };
    remove_gateway_entry(spec, &cur_bytes, &snap.server_key).is_ok_and(|(_, changed, _)| !changed)
}

/// 读取指定快照的备份内容、当前目标文件内容与恢复预览（用于 `mcp_get_snapshot` 远程审阅）。
pub fn get_snapshot_content(
    env: &ClientEnv,
    snapshot_dir: &Path,
    snapshot_id: &str,
) -> Result<McpClientSnapshotContent, McpGatewayError> {
    let mut snap = find_snapshot_by_id(snapshot_dir, snapshot_id)?;
    snap.matches_current = compute_snapshot_matches_current(env, &snap);

    let (spec, target_path) = resolve_whitelisted_path(&snap.client, Some(&snap.target_path), env)?;
    let cur_bytes = read_bounded_file(&target_path)?.unwrap_or_default();

    let snap_bytes = if snap.existed_before {
        let bf = snap.backup_file.as_deref().ok_or_else(|| {
            McpGatewayError::ClientConfig(format!("empty backup file for snapshot {}", snap.id))
        })?;
        let backup_path = resolve_safe_backup_path(snapshot_dir, bf)?;
        read_bounded_file(&backup_path)?.ok_or_else(|| {
            McpGatewayError::ClientConfig(format!("backup file {bf:?} missing"))
        })?
    } else {
        Vec::new()
    };

    let restored_preview_bytes = if snap.existed_before {
        snap_bytes.clone()
    } else if cur_bytes.is_empty() {
        Vec::new()
    } else {
        match remove_gateway_entry(spec, &cur_bytes, &snap.server_key) {
            Ok((_, _, true)) => Vec::new(),
            Ok((next, _, false)) => next,
            Err(_) => cur_bytes.clone(),
        }
    };

    let binary = snap_bytes.contains(&0)
        || cur_bytes.contains(&0)
        || std::str::from_utf8(&snap_bytes).is_err()
        || std::str::from_utf8(&cur_bytes).is_err();

    let (snapshot_content, current_content, restored_preview_content) = if binary {
        (String::new(), String::new(), String::new())
    } else {
        (
            String::from_utf8_lossy(&snap_bytes).into_owned(),
            String::from_utf8_lossy(&cur_bytes).into_owned(),
            String::from_utf8_lossy(&restored_preview_bytes).into_owned(),
        )
    };

    Ok(McpClientSnapshotContent {
        snapshot: snap,
        snapshot_content,
        current_content,
        restored_preview_content,
        snapshot_bytes: snap_bytes.len(),
        current_bytes: cur_bytes.len(),
        truncated: false,
        binary,
    })
}

/// 按快照 ID 带跨进程文件锁、CAS 哈希守卫与 `pre_restore` 保护备份执行安全回滚，返回完整恢复报告。
pub fn restore_snapshot_detailed(
    env: &ClientEnv,
    snapshot_dir: &Path,
    snapshot_id: &str,
    expected_sha256: Option<&str>,
) -> Result<McpClientRestoreResult, McpGatewayError> {
    let snap = find_snapshot_by_id(snapshot_dir, snapshot_id)?;
    let (spec, target_path) = resolve_whitelisted_path(&snap.client, Some(&snap.target_path), env)?;
    let _lock = acquire_target_file_lock(&target_path)?;

    if let Some(exp) = expected_sha256.map(str::trim).filter(|s| !s.is_empty()) {
        let cur_hash = file_sha256(&target_path)?.unwrap_or_default();
        if !cur_hash.eq_ignore_ascii_case(exp) {
            return Err(McpGatewayError::SnapshotCasMismatch(format!(
                "current sha256 {cur_hash:?} != expected {exp:?}"
            )));
        }
    }

    if compute_snapshot_matches_current(env, &snap) {
        return Ok(McpClientRestoreResult {
            ok: true,
            restored_id: snap.id,
            client: snap.client,
            target_path: snap.target_path,
            removed_file: false,
            pre_restore_snapshot_id: None,
            already_matched: true,
            reused_existing_backup: false,
            backup_created: false,
        });
    }

    let orig_bytes = if snap.existed_before {
        let bf = snap.backup_file.as_deref().ok_or_else(|| {
            McpGatewayError::ClientConfig(format!("empty backup file for snapshot {}", snap.id))
        })?;
        let backup_path = resolve_safe_backup_path(snapshot_dir, bf)?;
        read_bounded_file(&backup_path)?.ok_or_else(|| {
            McpGatewayError::ClientConfig(format!("backup file {bf:?} missing"))
        })?
    } else {
        Vec::new()
    };

    let cur_opt = read_bounded_file(&target_path)?;
    let (cur_bytes, cur_exists) = match cur_opt {
        Some(b) => (b, true),
        None => (Vec::new(), false),
    };
    let (pre_snap, reused) = record_or_reuse_snapshot(
        env,
        snapshot_dir,
        spec.id,
        &target_path,
        &cur_bytes,
        cur_exists,
        &snap.server_key,
        &[],
        McpSnapshotKind::PreRestore,
    )?;

    if snap.existed_before {
        sys::fs_atomic::write_atomic(&target_path, &orig_bytes)?;
        return Ok(McpClientRestoreResult {
            ok: true,
            restored_id: snap.id,
            client: snap.client,
            target_path: snap.target_path,
            removed_file: false,
            pre_restore_snapshot_id: Some(pre_snap.id),
            already_matched: false,
            reused_existing_backup: reused,
            backup_created: !reused,
        });
    }

    let removed_file = remove_gateway_from_created_file_cas(spec, &target_path, &snap.server_key)?;
    Ok(McpClientRestoreResult {
        ok: true,
        restored_id: snap.id,
        client: snap.client,
        target_path: snap.target_path,
        removed_file,
        pre_restore_snapshot_id: Some(pre_snap.id),
        already_matched: false,
        reused_existing_backup: reused,
        backup_created: !reused,
    })
}

/// 按快照 ID 执行安全回滚（兼容原有无返回值接口）。
pub fn restore_snapshot(
    env: &ClientEnv,
    snapshot_dir: &Path,
    snapshot_id: &str,
    expected_sha256: Option<&str>,
) -> Result<(), McpGatewayError> {
    let _ = restore_snapshot_detailed(env, snapshot_dir, snapshot_id, expected_sha256)?;
    Ok(())
}

/// 删除单条快照或按客户端/保留数量裁剪旧快照，并同步回收无引用的备份文件。
pub fn delete_snapshots(
    snapshot_dir: &Path,
    snapshot_id: Option<&str>,
    client_id: Option<&str>,
    keep_latest: Option<usize>,
) -> Result<McpClientDeleteSnapshotsResult, McpGatewayError> {
    let _idx_guard = SNAPSHOT_INDEX_MU.lock().map_err(|_| {
        McpGatewayError::ClientConfig(String::from("snapshot index lock poisoned"))
    })?;
    let mut items = load_snapshot_index_locked(snapshot_dir)?;
    let before = items.len();

    let single_id = snapshot_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    let mut removed_backups: Vec<String> = Vec::new();
    if let Some(ref sid) = single_id {
        items.retain(|s| {
            if s.id == *sid {
                if let Some(ref bf) = s.backup_file {
                    removed_backups.push(bf.clone());
                }
                false
            } else {
                true
            }
        });
    } else {
        let filter_client = client_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|raw| {
                resolve_preset_client_id(raw)
                    .map(str::to_owned)
                    .unwrap_or_else(|| raw.to_ascii_lowercase())
            });
        let keep = keep_latest.unwrap_or(0);
        // 按创建时间倒序，按 target_key 分组保留最新 keep 条。
        items.sort_by_key(|a| std::cmp::Reverse(a.created_at_ms));
        let mut kept_per_target: foldhash::HashMap<String, usize> = foldhash::HashMap::default();
        items.retain(|s| {
            if let Some(ref fc) = filter_client {
                if s.client != *fc {
                    return true;
                }
            }
            if keep == 0 {
                if let Some(ref bf) = s.backup_file {
                    removed_backups.push(bf.clone());
                }
                return false;
            }
            let key = format!("{}|{}", s.client, s.target_path);
            let cnt = kept_per_target.entry(key).or_insert(0);
            if *cnt < keep {
                *cnt += 1;
                true
            } else {
                if let Some(ref bf) = s.backup_file {
                    removed_backups.push(bf.clone());
                }
                false
            }
        });
    }

    let deleted_count = before.saturating_sub(items.len());
    if deleted_count > 0 {
        save_snapshot_index_locked(snapshot_dir, &items)?;
        cleanup_unreferenced_backups(snapshot_dir, &items, &removed_backups);
    }

    Ok(McpClientDeleteSnapshotsResult {
        ok: true,
        deleted_count,
        id: single_id,
    })
}

fn remove_gateway_from_created_file_cas(
    spec: &ClientSpec,
    target_path: &Path,
    server_key: &str,
) -> Result<bool, McpGatewayError> {
    for _ in 0..MAX_APPLY_CAS_ATTEMPTS {
        let Some(cur_bytes) = read_bounded_file(target_path)? else {
            return Ok(false);
        };
        let expected_hash = sha256_hex(&cur_bytes);
        let (next_bytes, changed, empty_doc) = remove_gateway_entry(spec, &cur_bytes, server_key)?;
        if !changed {
            return Ok(false);
        }
        let Some(latest_hash) = file_sha256(target_path)? else {
            return Ok(false);
        };
        if latest_hash != expected_hash {
            continue;
        }
        if empty_doc {
            let resolved = sys::fs_atomic::resolve_atomic_target(target_path)?;
            if let Err(err) = fs::remove_file(&resolved) {
                if err.kind() != std::io::ErrorKind::NotFound {
                    return Err(McpGatewayError::Io(err));
                }
            }
            return Ok(true);
        }
        sys::fs_atomic::write_atomic(target_path, &next_bytes)?;
        return Ok(false);
    }
    Err(McpGatewayError::SnapshotCasMismatch(String::from(
        "target file changed concurrently during created-file rollback",
    )))
}
