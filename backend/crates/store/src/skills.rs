//! 技能中心库 5 张域表持久化、私有源加密凭据解析、同步信封、`SAVEPOINT` 导入提交与内容寻址归档存储。

use std::collections::{BTreeMap, HashSet as StdHashSet};
use std::fs;
use std::path::PathBuf;

use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::mcp::MCP_SCOPE_GLOBAL;
use core_types::skill::{
    is_valid_skill_slug, SkillAssignment, SkillAuditSeverity, SkillConfigSnapshot,
    SkillConfigSyncEnvelope, SkillDeployMode, SkillImportCommitRequest, SkillImportCommitResponse,
    SkillImportItemResult, SkillImportItemStatus, SkillMachineStatus,
    SkillMachinesOverviewResponse, SkillRecord, SkillReportRequest, SkillScope, SkillSettings,
    SkillSource, SkillSourceAuthType, SkillSourceKind, SkillSyncState,
    SKILL_DEFAULT_MAX_COMPRESSED_BYTES,
    SKILL_DEFAULT_MAX_FILE_COUNT, SKILL_DEFAULT_MAX_UNCOMPRESSED_BYTES,
    SKILL_DEFAULT_UPDATE_INTERVAL_HOURS, SKILL_MAX_SNAPSHOTS_PER_MACHINE,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rusqlite::{params, Connection, OptionalExtension};

use crate::crypto::{
    decrypt_secret, encrypt_secret, mcp_secret_aad, new_skill_source_id, sha256_hex,
    skill_source_token_aad, ENC_VERSION_V1,
};
use crate::mcp::{read_mcp_device_override_conn, validate_mcp_secret_name};
use crate::sqlite::SqliteStore;
use crate::{SkillStore, StoreError};

pub fn is_valid_sha256_hex(raw: &str) -> bool {
    raw.len() == 64 && raw.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn has_control_chars(s: &str) -> bool {
    s.chars().any(|c| (c as u32) < 0x20 || (c as u32) == 0x7f)
}

fn is_safe_skill_resource_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id != "."
        && id != ".."
        && !id.contains("..")
        && !id.contains(['/', '\\', ' ', '\t', '\r', '\n'])
        && !has_control_chars(id)
}

fn sanitize_id_segment(raw: &str) -> String {
    let trimmed = raw.trim();
    let mut clean = true;
    let mut buf = String::with_capacity(trimmed.len());
    for ch in trimmed.chars() {
        if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.') {
            buf.push(ch);
        } else {
            clean = false;
            buf.push('_');
        }
    }
    let out = buf.trim_matches(['.', '_']);
    if out.is_empty() || !clean || out.len() > 32 {
        let digest = sha256_hex(trimmed.as_bytes());
        if out.is_empty() {
            return digest.get(..12).unwrap_or(&digest).to_owned();
        }
        let head = out.get(..out.len().min(20)).unwrap_or(out);
        let tail = digest.get(..8).unwrap_or(&digest);
        format!("{head}_{tail}")
    } else {
        out.to_owned()
    }
}

pub fn default_skill_record_id(
    scope: SkillScope,
    machine_id: &str,
    project_id: &str,
    slug: &str,
) -> String {
    match scope {
        SkillScope::DeviceLocal => format!("local_{}_{slug}", sanitize_id_segment(machine_id)),
        SkillScope::Project => format!("project_{}_{slug}", sanitize_id_segment(project_id)),
        SkillScope::Global => slug.to_owned(),
    }
}

fn deterministic_assignment_id(
    skill_id: &str,
    machine_id: &str,
    client_id: &str,
    target_key: &str,
    scope: SkillScope,
    project_id: &str,
) -> String {
    let sc = skill_scope_str(scope);
    let key = format!("{skill_id}\x00{machine_id}\x00{client_id}\x00{target_key}\x00{sc}\x00{project_id}");
    let hex = sha256_hex(key.as_bytes());
    format!("asg_{}", hex.get(..16).unwrap_or(&hex))
}

fn skill_scope_str(scope: SkillScope) -> &'static str {
    match scope {
        SkillScope::Global => "global",
        SkillScope::DeviceLocal => "device_local",
        SkillScope::Project => "project",
    }
}

fn parse_skill_scope(raw: &str) -> SkillScope {
    match raw.trim().to_ascii_lowercase().as_str() {
        "device_local" => SkillScope::DeviceLocal,
        "project" => SkillScope::Project,
        _ => SkillScope::Global,
    }
}

fn deploy_mode_str(mode: SkillDeployMode) -> &'static str {
    match mode {
        SkillDeployMode::Auto => "auto",
        SkillDeployMode::Symlink => "symlink",
        SkillDeployMode::Junction => "junction",
        SkillDeployMode::Copy => "copy",
        SkillDeployMode::External => "external",
    }
}

fn parse_deploy_mode_opt(raw: &str) -> Option<SkillDeployMode> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "auto" => Some(SkillDeployMode::Auto),
        "symlink" => Some(SkillDeployMode::Symlink),
        "junction" => Some(SkillDeployMode::Junction),
        "copy" => Some(SkillDeployMode::Copy),
        "external" => Some(SkillDeployMode::External),
        _ => None,
    }
}

fn audit_severity_str(s: SkillAuditSeverity) -> &'static str {
    match s {
        SkillAuditSeverity::None => "none",
        SkillAuditSeverity::Low => "low",
        SkillAuditSeverity::Medium => "medium",
        SkillAuditSeverity::High => "high",
    }
}

fn sync_state_str(st: SkillSyncState) -> &'static str {
    match st {
        SkillSyncState::Synced => "synced",
        SkillSyncState::Pending => "pending",
        SkillSyncState::Conflict => "conflict",
        SkillSyncState::Error => "error",
        SkillSyncState::Disabled => "disabled",
    }
}

fn enum_snake<T: serde::Serialize>(val: &T) -> Result<String, StoreError> {
    let s = serde_json::to_string(val)?;
    Ok(s.trim_matches('"').to_owned())
}

fn validate_skill_settings(mut s: SkillSettings) -> Result<SkillSettings, StoreError> {
    if s.update_check_interval_hours == 0 {
        s.update_check_interval_hours = SKILL_DEFAULT_UPDATE_INTERVAL_HOURS;
    }
    if !(1..=720).contains(&s.update_check_interval_hours) {
        return Err(StoreError::InvalidInput(String::from(
            "update_check_interval_hours must be in [1..=720]",
        )));
    }
    if s.max_bundle_compressed_bytes == 0 {
        s.max_bundle_compressed_bytes = SKILL_DEFAULT_MAX_COMPRESSED_BYTES;
    }
    if !(1024..=(100 << 20)).contains(&s.max_bundle_compressed_bytes) {
        return Err(StoreError::InvalidInput(String::from(
            "max_bundle_compressed_bytes out of range",
        )));
    }
    if s.max_bundle_uncompressed_bytes == 0 {
        s.max_bundle_uncompressed_bytes = SKILL_DEFAULT_MAX_UNCOMPRESSED_BYTES;
    }
    if !(1024..=(256 << 20)).contains(&s.max_bundle_uncompressed_bytes) {
        return Err(StoreError::InvalidInput(String::from(
            "max_bundle_uncompressed_bytes out of range",
        )));
    }
    if s.max_bundle_file_count == 0 {
        s.max_bundle_file_count = SKILL_DEFAULT_MAX_FILE_COUNT;
    }
    if !(1..=5000).contains(&s.max_bundle_file_count) {
        return Err(StoreError::InvalidInput(String::from(
            "max_bundle_file_count out of range",
        )));
    }
    if s.max_snapshots_per_machine == 0 {
        s.max_snapshots_per_machine = SKILL_MAX_SNAPSHOTS_PER_MACHINE;
    }
    if !(1..=100).contains(&s.max_snapshots_per_machine) {
        return Err(StoreError::InvalidInput(String::from(
            "max_snapshots_per_machine out of range",
        )));
    }

    let mut seen_custom = HashSet::new();
    for c in &mut s.custom_clients {
        c.id = c.id.trim().to_ascii_lowercase();
        if !is_valid_skill_slug(&c.id) {
            return Err(StoreError::InvalidInput(format!(
                "invalid custom client id {:?}",
                c.id
            )));
        }
        if !seen_custom.insert(c.id.clone()) {
            return Err(StoreError::InvalidInput(format!(
                "duplicate custom client id {:?}",
                c.id
            )));
        }
        if c.global_path.as_deref().map_or(true, |p| p.trim().is_empty())
            && c.project_path
                .as_deref()
                .map_or(true, |p| p.trim().is_empty())
        {
            return Err(StoreError::InvalidInput(format!(
                "custom client {:?} requires global_path or project_path",
                c.id
            )));
        }
    }
    s.custom_clients.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(s)
}

fn validate_skill_record(mut r: SkillRecord) -> Result<SkillRecord, StoreError> {
    r.slug = r.slug.trim().to_ascii_lowercase();
    if !is_valid_skill_slug(&r.slug) {
        return Err(StoreError::InvalidInput(format!(
            "invalid skill slug {:?}",
            r.slug
        )));
    }
    match r.scope {
        SkillScope::Global => {
            r.machine_id = None;
            r.project_id = None;
        }
        SkillScope::DeviceLocal => {
            let mid = r.machine_id.as_deref().unwrap_or("").trim().to_owned();
            if mid.is_empty() {
                return Err(StoreError::InvalidInput(String::from(
                    "machine_id is required when scope=device_local",
                )));
            }
            r.machine_id = Some(mid);
            r.project_id = None;
        }
        SkillScope::Project => {
            let pid = r.project_id.as_deref().unwrap_or("").trim().to_owned();
            if pid.is_empty() {
                return Err(StoreError::InvalidInput(String::from(
                    "project_id is required when scope=project",
                )));
            }
            r.project_id = Some(pid);
            r.machine_id = None;
        }
    }
    r.id = r.id.trim().to_owned();
    if r.id.is_empty() {
        r.id = default_skill_record_id(
            r.scope,
            r.machine_id.as_deref().unwrap_or(""),
            r.project_id.as_deref().unwrap_or(""),
            &r.slug,
        );
    }
    if !is_safe_skill_resource_id(&r.id) {
        return Err(StoreError::InvalidInput(format!(
            "invalid skill id {:?}",
            r.id
        )));
    }
    r.name = r.name.trim().to_owned();
    if r.name.is_empty() {
        r.name = r.slug.clone();
    }
    if let Some(sha) = r.bundle_sha256.as_deref() {
        let clean = sha.trim().to_ascii_lowercase();
        if !clean.is_empty() && !is_valid_sha256_hex(&clean) {
            return Err(StoreError::InvalidInput(format!(
                "invalid bundle_sha256 {clean:?}"
            )));
        }
        r.bundle_sha256 = (!clean.is_empty()).then_some(clean);
    }
    if let Some(sha) = r.tree_sha256.as_deref() {
        let clean = sha.trim().to_ascii_lowercase();
        if !clean.is_empty() && !is_valid_sha256_hex(&clean) {
            return Err(StoreError::InvalidInput(format!(
                "invalid tree_sha256 {clean:?}"
            )));
        }
        r.tree_sha256 = (!clean.is_empty()).then_some(clean);
    }
    if r.file_count == 0 && !r.files.is_empty() {
        r.file_count = r.files.len();
    }
    if r.total_bytes == 0 && !r.files.is_empty() {
        r.total_bytes = r.files.iter().map(|f| f.size).sum();
    }
    Ok(r)
}

fn validate_skill_assignment(mut a: SkillAssignment) -> Result<SkillAssignment, StoreError> {
    a.skill_id = a.skill_id.trim().to_owned();
    if !is_safe_skill_resource_id(&a.skill_id) {
        return Err(StoreError::InvalidInput(format!(
            "invalid assignment skill_id {:?}",
            a.skill_id
        )));
    }
    a.client_id = a.client_id.trim().to_ascii_lowercase();
    if !is_safe_skill_resource_id(&a.client_id) {
        return Err(StoreError::InvalidInput(format!(
            "invalid assignment client_id {:?}",
            a.client_id
        )));
    }
    let mid = a
        .machine_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "*")
        .map(str::to_owned);
    a.machine_id = mid;
    a.target_key = a
        .target_key
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    a.project_id = a
        .project_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    a.id = Some(deterministic_assignment_id(
        &a.skill_id,
        a.machine_id.as_deref().unwrap_or(""),
        &a.client_id,
        a.target_key.as_deref().unwrap_or(""),
        a.scope,
        a.project_id.as_deref().unwrap_or(""),
    ));
    Ok(a)
}

fn validate_skill_source(mut src: SkillSource) -> Result<SkillSource, StoreError> {
    src.id = src.id.trim().to_owned();
    if src.id.is_empty() {
        src.id = new_skill_source_id();
    }
    if !is_safe_skill_resource_id(&src.id) {
        return Err(StoreError::InvalidInput(format!(
            "invalid skill source id {:?}",
            src.id
        )));
    }
    src.name = src.name.trim().to_owned();
    if src.name.is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "skill source name is required",
        )));
    }
    src.repo_url = src.repo_url.trim().to_owned();
    if src.repo_url.is_empty() || src.repo_url.starts_with('-') || has_control_chars(&src.repo_url)
    {
        return Err(StoreError::InvalidInput(format!(
            "unsafe repo_url {:?}",
            src.repo_url
        )));
    }
    if let Some(ref sp) = src.subpath {
        let s = sp.trim();
        if s.starts_with('-') || s.contains("..") || has_control_chars(s) {
            return Err(StoreError::InvalidInput(format!("unsafe subpath {s:?}")));
        }
        src.subpath = (!s.is_empty()).then(|| s.to_owned());
    }
    if let Some(ref sn) = src.secret_name {
        let s = sn.trim();
        if !s.is_empty() {
            src.secret_name = Some(validate_mcp_secret_name(s)?);
        } else {
            src.secret_name = None;
        }
    }
    Ok(src)
}

pub fn compute_skill_config_hash(env: &SkillConfigSyncEnvelope) -> Result<String, StoreError> {
    let mut canon = env.clone();
    canon.config_hash.clear();
    canon.generated_at_ms = 0;
    let bytes = serde_json::to_vec(&canon)?;
    Ok(sha256_hex(&bytes))
}

fn read_skill_settings_conn(
    conn: &Connection,
) -> Result<(i64, SkillSettings, TimestampMs), StoreError> {
    let row: Option<(i64, String, i64)> = conn
        .query_row(
            "SELECT config_version, settings_json, updated_at_ms FROM skill_settings WHERE id = 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    match row {
        Some((ver, raw, upd)) => {
            let mut settings = serde_json::from_str::<SkillSettings>(&raw).unwrap_or_default();
            settings.config_version = ver.max(1);
            if settings.updated_at_ms.is_none() && upd > 0 {
                settings.updated_at_ms = Some(upd);
            }
            Ok((ver.max(1), settings, upd))
        }
        None => {
            let def = SkillSettings {
                config_version: 1,
                ..Default::default()
            };
            Ok((1, def, 0))
        }
    }
}

fn bump_skill_version_conn(conn: &Connection, now_ms: TimestampMs) -> Result<i64, StoreError> {
    conn.execute(
        "UPDATE skill_settings SET config_version = config_version + 1, updated_at_ms = ?1 WHERE id = 1",
        params![now_ms],
    )?;
    let ver: i64 = conn.query_row(
        "SELECT config_version FROM skill_settings WHERE id = 1",
        [],
        |r| r.get(0),
    )?;
    Ok(ver)
}

fn read_all_skill_records_conn(conn: &Connection) -> Result<Vec<SkillRecord>, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT record_json, created_at_ms, updated_at_ms FROM skill_records ORDER BY slug ASC, id ASC",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, i64>(2)?,
        ))
    })?;
    let mut out = Vec::new();
    for item in rows {
        let (raw, created_ms, upd_ms) = item?;
        if let Ok(mut rec) = serde_json::from_str::<SkillRecord>(&raw) {
            if rec.created_at_ms <= 0 {
                rec.created_at_ms = created_ms;
            }
            if rec.updated_at_ms <= 0 {
                rec.updated_at_ms = upd_ms;
            }
            out.push(rec);
        }
    }
    Ok(out)
}

fn read_all_skill_assignments_conn(conn: &Connection) -> Result<Vec<SkillAssignment>, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT id, skill_id, machine_id, client_id, target_key, scope, project_id,
                enabled, deploy_mode, updated_at_ms
         FROM skill_assignments
         ORDER BY skill_id ASC, machine_id ASC, client_id ASC, target_key ASC, scope ASC, project_id ASC",
    )?;
    let rows = stmt.query_map([], |r| {
        let id: String = r.get(0)?;
        let mid: String = r.get(2)?;
        let tkey: String = r.get(4)?;
        let sc: String = r.get(5)?;
        let pid: String = r.get(6)?;
        let enabled: i64 = r.get(7)?;
        let mode: String = r.get(8)?;
        let upd: i64 = r.get(9)?;
        Ok(SkillAssignment {
            id: Some(id),
            skill_id: r.get(1)?,
            machine_id: (!mid.is_empty()).then_some(mid),
            client_id: r.get(3)?,
            target_key: (!tkey.is_empty()).then_some(tkey),
            scope: parse_skill_scope(&sc),
            project_id: (!pid.is_empty()).then_some(pid),
            enabled: enabled != 0,
            deploy_mode: parse_deploy_mode_opt(&mode),
            clear_machine_overrides: false,
            updated_at_ms: (upd > 0).then_some(upd),
        })
    })?;
    let mut out = Vec::new();
    for item in rows {
        out.push(item?);
    }
    Ok(out)
}

fn read_all_skill_sources_conn(conn: &Connection) -> Result<Vec<SkillSource>, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT source_json, created_at_ms, updated_at_ms FROM skill_sources ORDER BY name ASC, id ASC",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, i64>(2)?,
        ))
    })?;
    let mut out = Vec::new();
    for item in rows {
        let (raw, created_ms, upd_ms) = item?;
        if let Ok(mut src) = serde_json::from_str::<SkillSource>(&raw) {
            if src.created_at_ms <= 0 {
                src.created_at_ms = created_ms;
            }
            if src.updated_at_ms <= 0 {
                src.updated_at_ms = upd_ms;
            }
            out.push(src);
        }
    }
    Ok(out)
}

fn upsert_skill_record_conn(
    conn: &Connection,
    mut rec: SkillRecord,
    now_ms: TimestampMs,
) -> Result<(SkillRecord, bool), StoreError> {
    let existing: Option<(String, i64)> = conn
        .query_row(
            "SELECT id, created_at_ms FROM skill_records WHERE id = ?1",
            params![rec.id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let was_update = existing.is_some();
    if let Some((_, created_ms)) = existing {
        rec.created_at_ms = created_ms;
    } else if rec.created_at_ms <= 0 {
        rec.created_at_ms = now_ms;
    }
    rec.updated_at_ms = now_ms;

    // 校验 (scope, machine_id, project_id, slug) 唯一性防止不同 ID 撞同一逻辑槽位。
    let scope_str = skill_scope_str(rec.scope);
    let mid = rec.machine_id.as_deref().unwrap_or("");
    let pid = rec.project_id.as_deref().unwrap_or("");
    let conflict_id: Option<String> = conn
        .query_row(
            "SELECT id FROM skill_records
             WHERE scope = ?1 AND machine_id = ?2 AND project_id = ?3 AND slug = ?4 AND id != ?5",
            params![scope_str, mid, pid, rec.slug, rec.id],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(other_id) = conflict_id {
        return Err(StoreError::Conflict(format!(
            "skill slug {} already owned by {}",
            rec.slug, other_id
        )));
    }

    let source_kind = enum_snake(&rec.origin.kind)?;
    let tags_json = serde_json::to_string(&rec.tags)?;
    let record_json = serde_json::to_string(&rec)?;
    conn.execute(
        "INSERT INTO skill_records(
           id, slug, name, description, scope, machine_id, project_id,
           source_kind, bundle_sha256, tree_sha256, bundle_size, file_count,
           tags_json, audit_risk_level, enabled, record_json, created_at_ms, updated_at_ms
         ) VALUES(
           ?1, ?2, ?3, ?4, ?5, ?6, ?7,
           ?8, ?9, ?10, ?11, ?12,
           ?13, ?14, ?15, ?16, ?17, ?18
         )
         ON CONFLICT(id) DO UPDATE SET
           slug = excluded.slug,
           name = excluded.name,
           description = excluded.description,
           scope = excluded.scope,
           machine_id = excluded.machine_id,
           project_id = excluded.project_id,
           source_kind = excluded.source_kind,
           bundle_sha256 = excluded.bundle_sha256,
           tree_sha256 = excluded.tree_sha256,
           bundle_size = excluded.bundle_size,
           file_count = excluded.file_count,
           tags_json = excluded.tags_json,
           audit_risk_level = excluded.audit_risk_level,
           enabled = excluded.enabled,
           record_json = excluded.record_json,
           updated_at_ms = excluded.updated_at_ms",
        params![
            rec.id,
            rec.slug,
            rec.name,
            rec.description.as_deref().unwrap_or(""),
            scope_str,
            mid,
            pid,
            source_kind,
            rec.bundle_sha256.as_deref().unwrap_or(""),
            rec.tree_sha256.as_deref().unwrap_or(""),
            rec.total_bytes,
            rec.file_count as i64,
            tags_json,
            audit_severity_str(rec.audit.risk_level),
            i64::from(rec.enabled),
            record_json,
            rec.created_at_ms,
            rec.updated_at_ms,
        ],
    )?;
    Ok((rec, was_update))
}

fn upsert_skill_assignment_conn(
    conn: &Connection,
    mut a: SkillAssignment,
    now_ms: TimestampMs,
) -> Result<SkillAssignment, StoreError> {
    let aid = a.id.clone().unwrap_or_else(|| {
        deterministic_assignment_id(
            &a.skill_id,
            a.machine_id.as_deref().unwrap_or(""),
            &a.client_id,
            a.target_key.as_deref().unwrap_or(""),
            a.scope,
            a.project_id.as_deref().unwrap_or(""),
        )
    });
    a.id = Some(aid.clone());
    a.updated_at_ms = Some(now_ms);
    let mid = a.machine_id.as_deref().unwrap_or("");
    let tkey = a.target_key.as_deref().unwrap_or("");
    let sc = skill_scope_str(a.scope);
    let pid = a.project_id.as_deref().unwrap_or("");
    let mode_str = a.deploy_mode.map(deploy_mode_str).unwrap_or("");

    conn.execute(
        "INSERT INTO skill_assignments(
           id, skill_id, machine_id, client_id, target_key, scope, project_id,
           enabled, deploy_mode, updated_at_ms
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
         ON CONFLICT(skill_id, machine_id, client_id, target_key, scope, project_id) DO UPDATE SET
           enabled = excluded.enabled,
           deploy_mode = excluded.deploy_mode,
           updated_at_ms = excluded.updated_at_ms",
        params![
            aid,
            a.skill_id,
            mid,
            a.client_id,
            tkey,
            sc,
            pid,
            i64::from(a.enabled),
            mode_str,
            now_ms,
        ],
    )?;
    if a.clear_machine_overrides && mid.is_empty() {
        conn.execute(
            "DELETE FROM skill_assignments
             WHERE skill_id = ?1 AND client_id = ?2 AND target_key = ?3
               AND scope = ?4 AND project_id = ?5 AND machine_id != ''",
            params![a.skill_id, a.client_id, tkey, sc, pid],
        )?;
    }
    Ok(a)
}

fn bundle_file_path(db_dir: &std::path::Path, sha256: &str) -> PathBuf {
    db_dir.join("skill-bundles").join(format!("{sha256}.tar.gz"))
}

impl SkillStore for SqliteStore {
    fn get_skill_config_snapshot(&self) -> Result<SkillConfigSnapshot, StoreError> {
        let conn = self.borrow_reader()?;
        let (version, settings, updated_at_ms) = read_skill_settings_conn(&conn)?;
        let skills = read_all_skill_records_conn(&conn)?;
        let assignments = read_all_skill_assignments_conn(&conn)?;
        let sources = read_all_skill_sources_conn(&conn)?;
        drop(conn);
        let machines = self.list_skill_machines()?.machines;
        Ok(SkillConfigSnapshot {
            version,
            settings,
            skills,
            assignments,
            sources,
            machines,
            updated_at_ms,
        })
    }

    fn get_skill_config_version(&self) -> Result<i64, StoreError> {
        let conn = self.borrow_reader()?;
        let (ver, _, _) = read_skill_settings_conn(&conn)?;
        Ok(ver)
    }

    fn get_skill_settings(&self) -> Result<SkillSettings, StoreError> {
        let conn = self.borrow_reader()?;
        let (_, settings, _) = read_skill_settings_conn(&conn)?;
        Ok(settings)
    }

    fn update_skill_settings(
        &self,
        settings: &SkillSettings,
    ) -> Result<(SkillSettings, i64), StoreError> {
        let mut norm = validate_skill_settings(settings.clone())?;
        let now_ms = now_timestamp_ms();
        norm.updated_at_ms = Some(now_ms);
        let custom_json = serde_json::to_string(&norm.custom_clients)?;
        let (saved, ver) = self.with_immediate_tx(|tx| {
            let (cur_ver, _, _) = read_skill_settings_conn(tx)?;
            let next_ver = cur_ver + 1;
            norm.config_version = next_ver;
            let settings_json = serde_json::to_string(&norm)?;
            tx.execute(
                "INSERT INTO skill_settings(
                   id, config_version, online_discovery_enabled, auto_check_updates,
                   default_deploy_mode, custom_clients_json, settings_json, updated_at_ms
                 ) VALUES(1, ?1, ?2, ?3, ?4, ?5, ?6, ?7)
                 ON CONFLICT(id) DO UPDATE SET
                   config_version = excluded.config_version,
                   online_discovery_enabled = excluded.online_discovery_enabled,
                   auto_check_updates = excluded.auto_check_updates,
                   default_deploy_mode = excluded.default_deploy_mode,
                   custom_clients_json = excluded.custom_clients_json,
                   settings_json = excluded.settings_json,
                   updated_at_ms = excluded.updated_at_ms",
                params![
                    next_ver,
                    i64::from(norm.enable_public_markets),
                    i64::from(norm.auto_check_updates),
                    deploy_mode_str(norm.default_deploy_mode),
                    custom_json,
                    settings_json,
                    now_ms,
                ],
            )?;
            Ok((norm, next_ver))
        })?;
        Ok((saved, ver))
    }

    fn list_skill_records(&self) -> Result<Vec<SkillRecord>, StoreError> {
        let conn = self.borrow_reader()?;
        read_all_skill_records_conn(&conn)
    }

    fn get_skill_record(&self, id: &str) -> Result<SkillRecord, StoreError> {
        let sid = id.trim();
        let conn = self.borrow_reader()?;
        let row: Option<(String, i64, i64)> = conn
            .query_row(
                "SELECT record_json, created_at_ms, updated_at_ms FROM skill_records WHERE id = ?1",
                params![sid],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let Some((raw, created_ms, upd_ms)) = row else {
            return Err(StoreError::SkillNotFound(sid.to_owned()));
        };
        let mut rec: SkillRecord = serde_json::from_str(&raw)?;
        if rec.created_at_ms <= 0 {
            rec.created_at_ms = created_ms;
        }
        if rec.updated_at_ms <= 0 {
            rec.updated_at_ms = upd_ms;
        }
        Ok(rec)
    }

    fn upsert_skill_record(&self, rec: &SkillRecord) -> Result<(SkillRecord, i64), StoreError> {
        let norm = validate_skill_record(rec.clone())?;
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let (saved, _) = upsert_skill_record_conn(tx, norm, now_ms)?;
            let ver = bump_skill_version_conn(tx, now_ms)?;
            Ok((saved, ver))
        })
    }

    fn delete_skill_record(&self, id: &str) -> Result<i64, StoreError> {
        let sid = id.trim();
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let n = tx.execute("DELETE FROM skill_records WHERE id = ?1", params![sid])?;
            if n == 0 {
                return Err(StoreError::SkillNotFound(sid.to_owned()));
            }
            tx.execute(
                "DELETE FROM skill_assignments WHERE skill_id = ?1",
                params![sid],
            )?;
            bump_skill_version_conn(tx, now_ms)
        })
    }

    fn list_skill_assignments(&self) -> Result<Vec<SkillAssignment>, StoreError> {
        let conn = self.borrow_reader()?;
        read_all_skill_assignments_conn(&conn)
    }

    fn upsert_skill_assignment(
        &self,
        assignment: &SkillAssignment,
    ) -> Result<(SkillAssignment, i64), StoreError> {
        let norm = validate_skill_assignment(assignment.clone())?;
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let saved = upsert_skill_assignment_conn(tx, norm, now_ms)?;
            let ver = bump_skill_version_conn(tx, now_ms)?;
            Ok((saved, ver))
        })
    }

    fn batch_upsert_skill_assignments(
        &self,
        items: &[SkillAssignment],
        clear_machine_overrides: bool,
    ) -> Result<i64, StoreError> {
        let mut prepared = Vec::with_capacity(items.len());
        for raw in items {
            let mut a = validate_skill_assignment(raw.clone())?;
            if clear_machine_overrides {
                a.clear_machine_overrides = true;
            }
            prepared.push(a);
        }
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            for a in prepared {
                let _ = upsert_skill_assignment_conn(tx, a, now_ms)?;
            }
            bump_skill_version_conn(tx, now_ms)
        })
    }

    fn delete_skill_assignment(&self, id: &str) -> Result<i64, StoreError> {
        let aid = id.trim();
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let n = tx.execute("DELETE FROM skill_assignments WHERE id = ?1", params![aid])?;
            if n == 0 {
                return Err(StoreError::SkillNotFound(aid.to_owned()));
            }
            bump_skill_version_conn(tx, now_ms)
        })
    }

    fn delete_skill_assignment_by_key(
        &self,
        skill_id: &str,
        machine_id: Option<&str>,
        client_id: &str,
        target_key: Option<&str>,
        scope: &str,
        project_id: Option<&str>,
    ) -> Result<i64, StoreError> {
        let sid = skill_id.trim();
        let mid = machine_id
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "*")
            .unwrap_or("");
        let cid = client_id.trim().to_ascii_lowercase();
        let tkey = target_key.map(str::trim).unwrap_or("");
        let sc = skill_scope_str(parse_skill_scope(scope));
        let pid = project_id.map(str::trim).unwrap_or("");
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "DELETE FROM skill_assignments
                 WHERE skill_id = ?1 AND machine_id = ?2 AND client_id = ?3
                   AND target_key = ?4 AND scope = ?5 AND project_id = ?6",
                params![sid, mid, cid, tkey, sc, pid],
            )?;
            if n == 0 {
                return Err(StoreError::SkillNotFound(format!("{sid}:{cid}")));
            }
            bump_skill_version_conn(tx, now_ms)
        })
    }

    fn list_skill_sources(&self) -> Result<Vec<SkillSource>, StoreError> {
        let conn = self.borrow_reader()?;
        read_all_skill_sources_conn(&conn)
    }

    fn get_skill_source(&self, id: &str) -> Result<SkillSource, StoreError> {
        let sid = id.trim();
        let conn = self.borrow_reader()?;
        let row: Option<(String, i64, i64)> = conn
            .query_row(
                "SELECT source_json, created_at_ms, updated_at_ms FROM skill_sources WHERE id = ?1",
                params![sid],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let Some((raw, created_ms, upd_ms)) = row else {
            return Err(StoreError::SkillNotFound(sid.to_owned()));
        };
        let mut src: SkillSource = serde_json::from_str(&raw)?;
        if src.created_at_ms <= 0 {
            src.created_at_ms = created_ms;
        }
        if src.updated_at_ms <= 0 {
            src.updated_at_ms = upd_ms;
        }
        Ok(src)
    }

    fn upsert_skill_source(
        &self,
        source: &SkillSource,
        secret_token: Option<&str>,
    ) -> Result<(SkillSource, i64), StoreError> {
        let mut norm = validate_skill_source(source.clone())?;
        let now_ms = now_timestamp_ms();
        let encrypted_token = match secret_token.map(str::trim).filter(|s| !s.is_empty()) {
            Some(plain) => {
                let key = self.get_master_key()?;
                let (nonce, ct) =
                    encrypt_secret(&key, &skill_source_token_aad(&norm.id), plain)?;
                Some((nonce, ct))
            }
            None => None,
        };

        let kind_str = enum_snake(&norm.kind)?;
        let auth_str = enum_snake(&norm.auth_type)?;

        self.with_immediate_tx(|tx| {
            let existing: Option<(i64, i64, String, String)> = tx
                .query_row(
                    "SELECT created_at_ms, enc_version, token_nonce, token_ciphertext
                     FROM skill_sources WHERE id = ?1",
                    params![norm.id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()?;

            let clear_inline = norm.auth_type == SkillSourceAuthType::None
                || (encrypted_token.is_none()
                    && norm
                        .secret_name
                        .as_deref()
                        .is_some_and(|s| !s.trim().is_empty()));
            let (created_ms, enc_ver, nonce, ct) = match (existing, encrypted_token) {
                (Some((c, _, _, _)), _) if clear_inline => (c, 0, String::new(), String::new()),
                (Some((c, _, _, _)), Some((n, cipher))) => (c, ENC_VERSION_V1, n, cipher),
                (Some((c, ev, n, cipher)), None) => (c, ev, n, cipher),
                (None, _) if clear_inline => (now_ms, 0, String::new(), String::new()),
                (None, Some((n, cipher))) => (now_ms, ENC_VERSION_V1, n, cipher),
                (None, None) => (now_ms, 0, String::new(), String::new()),
            };
            norm.created_at_ms = created_ms;
            norm.updated_at_ms = now_ms;
            let source_json = serde_json::to_string(&norm)?;

            tx.execute(
                "INSERT INTO skill_sources(
                   id, name, kind, repo_url, auth_type, secret_name,
                   enc_version, token_nonce, token_ciphertext, enabled,
                   source_json, created_at_ms, updated_at_ms
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
                 ON CONFLICT(id) DO UPDATE SET
                   name = excluded.name,
                   kind = excluded.kind,
                   repo_url = excluded.repo_url,
                   auth_type = excluded.auth_type,
                   secret_name = excluded.secret_name,
                   enc_version = excluded.enc_version,
                   token_nonce = excluded.token_nonce,
                   token_ciphertext = excluded.token_ciphertext,
                   enabled = excluded.enabled,
                   source_json = excluded.source_json,
                   updated_at_ms = excluded.updated_at_ms",
                params![
                    norm.id,
                    norm.name,
                    kind_str,
                    norm.repo_url,
                    auth_str,
                    norm.secret_name.as_deref().unwrap_or(""),
                    enc_ver,
                    nonce,
                    ct,
                    i64::from(norm.enabled),
                    source_json,
                    created_ms,
                    now_ms,
                ],
            )?;
            let ver = bump_skill_version_conn(tx, now_ms)?;
            Ok((norm, ver))
        })
    }

    fn delete_skill_source(&self, id: &str) -> Result<i64, StoreError> {
        let sid = id.trim();
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let n = tx.execute("DELETE FROM skill_sources WHERE id = ?1", params![sid])?;
            if n == 0 {
                return Err(StoreError::SkillNotFound(sid.to_owned()));
            }
            bump_skill_version_conn(tx, now_ms)
        })
    }

    fn resolve_skill_source_token(
        &self,
        source_id: &str,
        machine_id: Option<&str>,
    ) -> Result<Option<String>, StoreError> {
        let sid = source_id.trim();
        let conn = self.borrow_reader()?;
        let row: Option<(String, String, String, String)> = conn
            .query_row(
                "SELECT auth_type, secret_name, token_nonce, token_ciphertext
                 FROM skill_sources WHERE id = ?1",
                params![sid],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((auth_type, secret_name, nonce, ct)) = row else {
            return Err(StoreError::SkillNotFound(sid.to_owned()));
        };
        if auth_type.trim().eq_ignore_ascii_case("none") {
            return Ok(None);
        }
        if !nonce.is_empty() && !ct.is_empty() {
            let key = self.get_master_key()?;
            let plain = decrypt_secret(&key, &skill_source_token_aad(sid), &nonce, &ct)?;
            return Ok(Some(plain));
        }
        if !secret_name.is_empty() {
            let mut scopes = Vec::with_capacity(2);
            if let Some(mid) = machine_id.map(str::trim).filter(|s| !s.is_empty()) {
                scopes.push(format!("machine:{mid}"));
            }
            scopes.push(String::from(MCP_SCOPE_GLOBAL));
            for sc in scopes {
                let srow: Option<(String, String)> = conn
                    .query_row(
                        "SELECT nonce, ciphertext FROM mcp_secrets WHERE scope = ?1 AND name = ?2",
                        params![sc, secret_name],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()?;
                if let Some((sn, sct)) = srow {
                    let key = self.get_master_key()?;
                    let plain = decrypt_secret(&key, &mcp_secret_aad(&sc, &secret_name), &sn, &sct)?;
                    return Ok(Some(plain));
                }
            }
        }
        Ok(None)
    }

    fn build_skill_sync_envelope(
        &self,
        machine_id: &str,
    ) -> Result<SkillConfigSyncEnvelope, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let conn = self.borrow_reader()?;
        let (version, settings, _) = read_skill_settings_conn(&conn)?;
        let all_records = read_all_skill_records_conn(&conn)?;
        let skills: Vec<SkillRecord> = all_records
            .into_iter()
            .filter(|rec| {
                rec.scope != SkillScope::DeviceLocal
                    || rec.machine_id.as_deref() == Some(mid)
            })
            .collect();
        let all_assignments = read_all_skill_assignments_conn(&conn)?;
        let assignments: Vec<SkillAssignment> = all_assignments
            .into_iter()
            .filter(|a| {
                a.machine_id
                    .as_deref()
                    .map_or(true, |m| m.is_empty() || m == "*" || m == mid)
            })
            .collect();

        let mut cached_key: Option<[u8; 32]> = None;
        let mut ensure_key = || -> Result<[u8; 32], StoreError> {
            if let Some(k) = cached_key {
                return Ok(k);
            }
            let k = self.get_master_key()?;
            cached_key = Some(k);
            Ok(k)
        };

        let mut stmt = conn.prepare(
            "SELECT id, secret_name, token_nonce, token_ciphertext, source_json, created_at_ms, updated_at_ms
             FROM skill_sources ORDER BY name ASC, id ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, i64>(5)?,
                r.get::<_, i64>(6)?,
            ))
        })?;
        let mut sources = Vec::new();
        let mut resolved_secrets = BTreeMap::new();
        let mut needed_secret_names: HashSet<String> = HashSet::new();

        for item in rows {
            let (sid, secret_name, nonce, ct, raw_json, created_ms, upd_ms) = item?;
            let Ok(mut src) = serde_json::from_str::<SkillSource>(&raw_json) else {
                continue;
            };
            if src.created_at_ms <= 0 {
                src.created_at_ms = created_ms;
            }
            if src.updated_at_ms <= 0 {
                src.updated_at_ms = upd_ms;
            }
            let enabled = src.enabled;
            let auth_none = src.auth_type == SkillSourceAuthType::None;
            sources.push(src);
            if !enabled || auth_none {
                continue;
            }
            if !nonce.is_empty() && !ct.is_empty() {
                let key = ensure_key()?;
                let plain = decrypt_secret(&key, &skill_source_token_aad(&sid), &nonce, &ct)?;
                resolved_secrets.insert(format!("skill_source:{sid}"), plain);
            } else if !secret_name.is_empty() {
                needed_secret_names.insert(secret_name);
            }
        }
        drop(stmt);

        if !needed_secret_names.is_empty() {
            let machine_scope = format!("machine:{mid}");
            let mut mstmt = conn.prepare(
                "SELECT scope, name, nonce, ciphertext
                 FROM mcp_secrets
                 WHERE scope = ?1 OR scope = ?2
                 ORDER BY CASE WHEN scope = ?1 THEN 0 ELSE 1 END, name ASC",
            )?;
            let mrows = mstmt.query_map(params![MCP_SCOPE_GLOBAL, machine_scope], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                ))
            })?;
            for item in mrows {
                let (sc, nm, nonce, ct) = item?;
                if !needed_secret_names.contains(&nm) {
                    continue;
                }
                let key = ensure_key()?;
                let plain = decrypt_secret(&key, &mcp_secret_aad(&sc, &nm), &nonce, &ct)?;
                resolved_secrets.insert(nm, plain);
            }
            drop(mstmt);
        }

        let (ov, _) = read_mcp_device_override_conn(&conn, mid)?;
        let project_roots = ov.project_roots;

        let mut env = SkillConfigSyncEnvelope {
            version,
            config_hash: String::new(),
            machine_id: mid.to_owned(),
            generated_at_ms: now_timestamp_ms(),
            settings,
            skills,
            assignments,
            sources,
            project_roots,
            resolved_secrets,
        };
        env.config_hash = compute_skill_config_hash(&env)?;
        Ok(env)
    }

    fn commit_skill_import(
        &self,
        req: &SkillImportCommitRequest,
    ) -> Result<SkillImportCommitResponse, StoreError> {
        let mid = req.machine_id.trim();
        let now_ms = now_timestamp_ms();
        let mut results: Vec<Option<SkillImportItemResult>> = vec![None; req.items.len()];
        let mut created = 0_usize;
        let mut updated = 0_usize;
        let mut skipped = 0_usize;
        let mut conflict = 0_usize;
        let mut failed = 0_usize;
        let mut imported_ids = Vec::new();
        let mut warnings = Vec::new();

        struct PreparedItem {
            idx: usize,
            candidate_id: Option<String>,
            record: SkillRecord,
            assignments: Vec<SkillAssignment>,
            overwrite: bool,
            item_warnings: Vec<String>,
        }
        let mut prepared = Vec::with_capacity(req.items.len());

        for (i, raw) in req.items.iter().enumerate() {
            let mut rec = raw.record.clone();
            if rec.bundle_sha256.is_none() {
                rec.bundle_sha256 = raw
                    .bundle_sha256
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
            }
            if rec.scope == SkillScope::DeviceLocal && rec.machine_id.is_none() && !mid.is_empty() {
                rec.machine_id = Some(mid.to_owned());
            }
            if rec.origin.kind == SkillSourceKind::Github
                && rec.origin.raw_input.is_none()
                && rec.origin.repo_url.is_none()
            {
                rec.origin.kind = SkillSourceKind::ScanImport;
            }
            let norm_rec = match validate_skill_record(rec) {
                Ok(r) => r,
                Err(err) => {
                    failed += 1;
                    skipped += 1;
                    warnings.push(format!("skill {} validation failed: {err}", raw.record.slug));
                    if let Some(slot) = results.get_mut(i) {
                        *slot = Some(SkillImportItemResult {
                            candidate_id: raw.candidate_id.clone(),
                            slug: raw.record.slug.clone(),
                            skill_id: None,
                            scope: Some(raw.record.scope),
                            status: SkillImportItemStatus::Failed,
                            relinked: 0,
                            reason: Some(err.to_string()),
                            warnings: Vec::new(),
                        });
                    }
                    continue;
                }
            };

            let mut item_warnings = Vec::new();
            let mut norm_asgs = Vec::with_capacity(raw.assignments.len());
            for a_raw in &raw.assignments {
                let mut a = a_raw.clone();
                if a.skill_id.trim().is_empty() {
                    a.skill_id = norm_rec.id.clone();
                }
                match norm_rec.scope {
                    SkillScope::DeviceLocal => {
                        if a.machine_id
                            .as_deref()
                            .map_or(true, |m| m.trim().is_empty() || m.trim() == "*")
                        {
                            a.machine_id = norm_rec.machine_id.clone();
                        }
                    }
                    SkillScope::Global | SkillScope::Project => {
                        if !mid.is_empty() && a.machine_id.as_deref().map(str::trim) == Some(mid) {
                            a.machine_id = None;
                        }
                    }
                }
                match validate_skill_assignment(a) {
                    Ok(na) => norm_asgs.push(na),
                    Err(err) => {
                        let w = format!("跳过 {} 分配（{}）：{err}", norm_rec.slug, a_raw.client_id);
                        item_warnings.push(w.clone());
                        warnings.push(w);
                    }
                }
            }
            prepared.push(PreparedItem {
                idx: i,
                candidate_id: raw.candidate_id.clone(),
                record: norm_rec,
                assignments: norm_asgs,
                overwrite: raw.overwrite,
                item_warnings,
            });
        }

        let config_version = self.with_immediate_tx(|tx| {
            let mut mutated = false;
            for mut item in prepared {
                tx.execute_batch("SAVEPOINT sp_import_item")?;
                let scope_str = skill_scope_str(item.record.scope);
                let rmid = item.record.machine_id.as_deref().unwrap_or("");
                let rpid = item.record.project_id.as_deref().unwrap_or("");

                let mut existing_id: Option<String> = tx
                    .query_row(
                        "SELECT id FROM skill_records
                         WHERE scope = ?1 AND machine_id = ?2 AND project_id = ?3 AND slug = ?4",
                        params![scope_str, rmid, rpid, item.record.slug],
                        |r| r.get(0),
                    )
                    .optional()?;

                if existing_id.is_none() {
                    let by_id: Option<(String, String, String, String)> = tx
                        .query_row(
                            "SELECT id, scope, machine_id, project_id FROM skill_records WHERE id = ?1",
                            params![item.record.id],
                            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                        )
                        .optional()?;
                    if let Some((ex_id, ex_sc, ex_mid, ex_pid)) = by_id {
                        if ex_sc == scope_str && ex_mid == rmid && ex_pid == rpid {
                            existing_id = Some(ex_id);
                        } else {
                            item.record.id =
                                default_skill_record_id(item.record.scope, rmid, rpid, &item.record.slug);
                        }
                    }
                }

                if let Some(ref ex_id) = existing_id {
                    if !item.overwrite {
                        tx.execute_batch("RELEASE SAVEPOINT sp_import_item")?;
                        skipped += 1;
                        conflict += 1;
                        let reason = format!(
                            "中心库已存在同名技能 {}（{scope_str}），已按策略跳过",
                            item.record.slug
                        );
                        warnings.push(reason.clone());
                        if let Some(slot) = results.get_mut(item.idx) {
                            *slot = Some(SkillImportItemResult {
                                candidate_id: item.candidate_id,
                                slug: item.record.slug,
                                skill_id: Some(ex_id.clone()),
                                scope: Some(item.record.scope),
                                status: SkillImportItemStatus::Conflict,
                                relinked: 0,
                                reason: Some(reason),
                                warnings: item.item_warnings,
                            });
                        }
                        continue;
                    }
                    item.record.id = ex_id.clone();
                }

                match upsert_skill_record_conn(tx, item.record.clone(), now_ms) {
                    Ok((saved, was_update)) => {
                        let mut asg_err: Option<StoreError> = None;
                        for mut a in item.assignments {
                            a.skill_id = saved.id.clone();
                            a.id = Some(deterministic_assignment_id(
                                &a.skill_id,
                                a.machine_id.as_deref().unwrap_or(""),
                                &a.client_id,
                                a.target_key.as_deref().unwrap_or(""),
                                a.scope,
                                a.project_id.as_deref().unwrap_or(""),
                            ));
                            if let Err(err) = upsert_skill_assignment_conn(tx, a, now_ms) {
                                asg_err = Some(err);
                                break;
                            }
                        }
                        if let Some(err) = asg_err {
                            tx.execute_batch(
                                "ROLLBACK TO SAVEPOINT sp_import_item; RELEASE SAVEPOINT sp_import_item",
                            )?;
                            failed += 1;
                            skipped += 1;
                            warnings.push(format!("skill {} assignment failed: {err}", saved.slug));
                            if let Some(slot) = results.get_mut(item.idx) {
                                *slot = Some(SkillImportItemResult {
                                    candidate_id: item.candidate_id,
                                    slug: saved.slug,
                                    skill_id: None,
                                    scope: Some(saved.scope),
                                    status: SkillImportItemStatus::Failed,
                                    relinked: 0,
                                    reason: Some(err.to_string()),
                                    warnings: item.item_warnings,
                                });
                            }
                            continue;
                        }
                        tx.execute_batch("RELEASE SAVEPOINT sp_import_item")?;
                        let status = if was_update {
                            updated += 1;
                            SkillImportItemStatus::Updated
                        } else {
                            created += 1;
                            SkillImportItemStatus::Created
                        };
                        imported_ids.push(saved.id.clone());
                        if let Some(slot) = results.get_mut(item.idx) {
                            *slot = Some(SkillImportItemResult {
                                candidate_id: item.candidate_id,
                                slug: saved.slug,
                                skill_id: Some(saved.id),
                                scope: Some(saved.scope),
                                status,
                                relinked: 0,
                                reason: None,
                                warnings: item.item_warnings,
                            });
                        }
                        mutated = true;
                    }
                    Err(err) => {
                        tx.execute_batch(
                            "ROLLBACK TO SAVEPOINT sp_import_item; RELEASE SAVEPOINT sp_import_item",
                        )?;
                        let status = if matches!(err, StoreError::Conflict(_)) {
                            conflict += 1;
                            SkillImportItemStatus::Conflict
                        } else {
                            failed += 1;
                            SkillImportItemStatus::Failed
                        };
                        skipped += 1;
                        warnings.push(format!("skill {}: {err}", item.record.slug));
                        if let Some(slot) = results.get_mut(item.idx) {
                            *slot = Some(SkillImportItemResult {
                                candidate_id: item.candidate_id,
                                slug: item.record.slug,
                                skill_id: None,
                                scope: Some(item.record.scope),
                                status,
                                relinked: 0,
                                reason: Some(err.to_string()),
                                warnings: item.item_warnings,
                            });
                        }
                    }
                }
            }

            if mutated {
                bump_skill_version_conn(tx, now_ms)
            } else {
                let (v, _, _) = read_skill_settings_conn(tx)?;
                Ok(v)
            }
        })?;

        let items = results.into_iter().flatten().collect();
        Ok(SkillImportCommitResponse {
            ok: true,
            config_version,
            created,
            updated,
            skipped,
            conflict,
            failed,
            imported_ids,
            items,
            warnings,
        })
    }

    fn apply_skill_report(&self, req: &SkillReportRequest) -> Result<i64, StoreError> {
        let mid = if !req.machine_id.trim().is_empty() {
            req.machine_id.trim()
        } else {
            req.status.machine_id.trim()
        };
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let now_ms = if req.reported_at_ms > 0 {
            req.reported_at_ms
        } else {
            now_timestamp_ms()
        };
        let mut status = req.status.clone();
        status.machine_id = mid.to_owned();
        if status.updated_at_ms <= 0 {
            status.updated_at_ms = now_ms;
        }
        let req_mname = req
            .machine_name
            .as_deref()
            .or(status.machine_name.as_deref())
            .unwrap_or("")
            .trim()
            .to_owned();
        let req_plat = req
            .platform
            .as_deref()
            .or(status.platform.as_deref())
            .unwrap_or("")
            .trim()
            .to_owned();

        self.with_immediate_tx(|tx| {
            let mac: Option<(String, String)> = tx
                .query_row(
                    "SELECT machine_name, platform FROM machines WHERE machine_id = ?1",
                    params![mid],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let (mname, plat) = match mac {
                Some((mn, pl)) => {
                    tx.execute(
                        "UPDATE machines SET last_seen_at_ms = ?1, online = 1 WHERE machine_id = ?2",
                        params![now_ms, mid],
                    )?;
                    (
                        if !mn.is_empty() { mn } else { req_mname.clone() },
                        if !pl.is_empty() { pl } else { req_plat.clone() },
                    )
                }
                None => {
                    let name = if req_mname.is_empty() { mid } else { req_mname.as_str() };
                    tx.execute(
                        "INSERT INTO machines(
                           machine_id, machine_name, name_locked, platform, arch, version, binary_sha256, online, last_seen_at_ms
                         ) VALUES(?1, ?2, 0, ?3, '', '', '', 1, ?4)
                         ON CONFLICT(machine_id) DO UPDATE SET last_seen_at_ms = excluded.last_seen_at_ms, online = 1",
                        params![mid, name, req_plat.as_str(), now_ms],
                    )?;
                    (name.to_owned(), req_plat.clone())
                }
            };
            status.machine_name = Some(if mname.is_empty() {
                mid.to_owned()
            } else {
                mname
            });
            status.platform = (!plat.is_empty()).then_some(plat);
            status.online = true;
            let status_json = serde_json::to_string(&status)?;
            tx.execute(
                "INSERT INTO skill_machine_status(
                   machine_id, sync_state, config_version, status_json, updated_at_ms
                 ) VALUES(?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(machine_id) DO UPDATE SET
                   sync_state = excluded.sync_state,
                   config_version = excluded.config_version,
                   status_json = excluded.status_json,
                   updated_at_ms = excluded.updated_at_ms",
                params![
                    mid,
                    sync_state_str(status.sync_state),
                    status.config_version,
                    status_json,
                    now_ms,
                ],
            )?;
            let (ver, _, _) = read_skill_settings_conn(tx)?;
            Ok(ver)
        })
    }

    fn list_skill_machines(&self) -> Result<SkillMachinesOverviewResponse, StoreError> {
        let conn = self.borrow_reader()?;
        let (config_version, _, _) = read_skill_settings_conn(&conn)?;

        let mut by_id: HashMap<String, SkillMachineStatus> = HashMap::new();
        {
            let mut stmt = conn.prepare(
                "SELECT machine_id, machine_name, platform, online FROM machines",
            )?;
            let rows = stmt.query_map([], |r| {
                let mid: String = r.get(0)?;
                let name: String = r.get(1)?;
                let plat: String = r.get(2)?;
                let online: i64 = r.get(3)?;
                Ok(SkillMachineStatus {
                    machine_id: mid.clone(),
                    machine_name: Some(if name.is_empty() { mid } else { name }),
                    platform: (!plat.is_empty()).then_some(plat),
                    online: online != 0,
                    sync_state: SkillSyncState::Pending,
                    config_version: 0,
                    config_hash: None,
                    central_store_dir: None,
                    managed_skill_count: 0,
                    deployed_count: 0,
                    unmanaged_count: 0,
                    conflict_count: 0,
                    snapshot_count: 0,
                    pending_bundles: Vec::new(),
                    clients: Vec::new(),
                    universal_dir: None,
                    conflicts: Vec::new(),
                    last_error: None,
                    last_synced_at_ms: None,
                    updated_at_ms: 0,
                })
            })?;
            for item in rows {
                let st = item?;
                by_id.insert(st.machine_id.clone(), st);
            }
        }

        {
            let mut stmt = conn.prepare(
                "SELECT machine_id, status_json, updated_at_ms FROM skill_machine_status",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            })?;
            for item in rows {
                let (mid, raw, upd) = item?;
                let Some(base) = by_id.get(&mid).cloned() else {
                    continue;
                };
                if let Ok(mut st) = serde_json::from_str::<SkillMachineStatus>(&raw) {
                    st.machine_id = mid.clone();
                    if st.updated_at_ms <= 0 {
                        st.updated_at_ms = upd;
                    }
                    st.machine_name = base.machine_name.or(st.machine_name);
                    st.platform = base.platform.or(st.platform);
                    st.online = base.online;
                    by_id.insert(mid, st);
                }
            }
        }

        let mut machines: Vec<SkillMachineStatus> = by_id.into_values().collect();
        machines.sort_by(|a, b| {
            b.online
                .cmp(&a.online)
                .then_with(|| a.machine_name.cmp(&b.machine_name))
                .then_with(|| a.machine_id.cmp(&b.machine_id))
        });
        Ok(SkillMachinesOverviewResponse {
            config_version,
            machines,
        })
    }

    fn get_skill_machine_status(&self, machine_id: &str) -> Result<SkillMachineStatus, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let conn = self.borrow_reader()?;
        let mac: Option<(String, String, i64)> = conn
            .query_row(
                "SELECT machine_name, platform, online FROM machines WHERE machine_id = ?1",
                params![mid],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let Some((name, plat, online)) = mac else {
            return Err(StoreError::MachineNotFound(mid.to_owned()));
        };

        let status_row: Option<(String, i64)> = conn
            .query_row(
                "SELECT status_json, updated_at_ms FROM skill_machine_status WHERE machine_id = ?1",
                params![mid],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        match status_row {
            Some((raw, upd)) => {
                let mut st: SkillMachineStatus = serde_json::from_str(&raw)?;
                st.machine_id = mid.to_owned();
                if st.updated_at_ms <= 0 {
                    st.updated_at_ms = upd;
                }
                st.machine_name = Some(if name.is_empty() { mid.to_owned() } else { name });
                st.platform = (!plat.is_empty()).then_some(plat).or(st.platform);
                st.online = online != 0;
                Ok(st)
            }
            None => Ok(SkillMachineStatus {
                machine_id: mid.to_owned(),
                machine_name: Some(if name.is_empty() { mid.to_owned() } else { name }),
                platform: (!plat.is_empty()).then_some(plat),
                online: online != 0,
                sync_state: SkillSyncState::Pending,
                config_version: 0,
                config_hash: None,
                central_store_dir: None,
                managed_skill_count: 0,
                deployed_count: 0,
                unmanaged_count: 0,
                conflict_count: 0,
                snapshot_count: 0,
                pending_bundles: Vec::new(),
                clients: Vec::new(),
                universal_dir: None,
                conflicts: Vec::new(),
                last_error: None,
                last_synced_at_ms: None,
                updated_at_ms: 0,
            }),
        }
    }

    fn list_referenced_skill_bundle_shas(&self) -> Result<StdHashSet<String>, StoreError> {
        let conn = self.borrow_reader()?;
        let mut stmt = conn.prepare(
            "SELECT DISTINCT bundle_sha256 FROM skill_records WHERE bundle_sha256 != ''",
        )?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        let mut out = StdHashSet::new();
        for item in rows {
            let sha = item?.trim().to_ascii_lowercase();
            if !sha.is_empty() {
                out.insert(sha);
            }
        }
        Ok(out)
    }

    fn put_skill_bundle(
        &self,
        expected_sha256: Option<&str>,
        tar_gz_bytes: &[u8],
    ) -> Result<(String, bool), StoreError> {
        if tar_gz_bytes.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "skill bundle must not be empty",
            )));
        }
        let actual = sha256_hex(tar_gz_bytes);
        if let Some(exp) = expected_sha256.map(|s| s.trim().to_ascii_lowercase()) {
            if !exp.is_empty() && exp != actual {
                return Err(StoreError::InvalidInput(format!(
                    "skill bundle sha256 mismatch: expected {exp}, got {actual}"
                )));
            }
        }

        if let Some(db_dir) = self.db_dir() {
            let dir = db_dir.join("skill-bundles");
            fs::create_dir_all(&dir)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                if let Err(err) = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)) {
                    tracing::warn!(path = %dir.display(), error = %err, "设置 skill-bundles 目录权限失败");
                }
            }
            let target = bundle_file_path(db_dir, &actual);
            if target.exists() {
                return Ok((actual, true));
            }
            sys::fs_atomic::write_atomic(&target, tar_gz_bytes)
                .map_err(|e| StoreError::Io(std::io::Error::other(e.to_string())))?;
            return Ok((actual, false));
        }

        let mut map = self.mem_bundles_write()?;
        if map.contains_key(&actual) {
            return Ok((actual, true));
        }
        map.insert(actual.clone(), tar_gz_bytes.to_vec());
        Ok((actual, false))
    }

    fn get_skill_bundle(&self, sha256: &str) -> Result<Vec<u8>, StoreError> {
        let clean = sha256.trim().to_ascii_lowercase();
        if !is_valid_sha256_hex(&clean) {
            return Err(StoreError::InvalidInput(format!(
                "invalid bundle sha256 {clean:?}"
            )));
        }
        if let Some(db_dir) = self.db_dir() {
            let target = bundle_file_path(db_dir, &clean);
            return match fs::read(&target) {
                Ok(bytes) => Ok(bytes),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                    Err(StoreError::SkillNotFound(format!("bundle {clean}")))
                }
                Err(err) => Err(StoreError::Io(err)),
            };
        }
        let map = self.mem_bundles_read()?;
        map.get(&clean)
            .cloned()
            .ok_or_else(|| StoreError::SkillNotFound(format!("bundle {clean}")))
    }

    fn has_skill_bundle(&self, sha256: &str) -> bool {
        let clean = sha256.trim().to_ascii_lowercase();
        if !is_valid_sha256_hex(&clean) {
            return false;
        }
        if let Some(db_dir) = self.db_dir() {
            return bundle_file_path(db_dir, &clean).is_file();
        }
        self.mem_bundles_read()
            .map(|m| m.contains_key(&clean))
            .unwrap_or(false)
    }
}
