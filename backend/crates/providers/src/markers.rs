//! `~/.agent-status/markers/<agent>/<16-hex>.json` 本地原子标记总线（纯同步标准库，零异步运行时）。

use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

use core_types::common::{
    marker_session_hash, now_timestamp_ms, sanitize_agent_slug, TimestampMs,
};
use core_types::session::{MarkerEntry, SessionState};
use foldhash::{HashMap, HashMapExt};
use sys::fs_atomic::write_atomic_mode;

use crate::config::MarkerRoot;
use crate::usage_common::file_mtime_ms;
use crate::ProviderError;

/// 读取到的标记条目及其来源元数据（含是否跨 WSL 边界标识与文件修改时间）。
#[derive(Debug, Clone)]
pub struct MarkerWithMeta {
    pub entry: MarkerEntry,
    pub cross_boundary: bool,
    pub file_mtime_ms: TimestampMs,
}

/// 计算单条会话标记文件的规范路径 `<markers_dir>/<agent>/<16-hex>.json`。
pub fn marker_file_path(markers_dir: &Path, agent: &str, session_id: &str) -> PathBuf {
    let slug = sanitize_agent_slug(agent);
    let stem = marker_session_hash(session_id);
    markers_dir.join(slug).join(format!("{stem}.json"))
}

/// 原子写入本地状态标记（权限 `0600`，非 `confirm` 状态自动清空 `attention_reason`）。
pub fn write_marker_atomic(
    markers_dir: &Path,
    mut entry: MarkerEntry,
) -> Result<PathBuf, ProviderError> {
    if markers_dir.as_os_str().is_empty() {
        return Err(ProviderError::Config(String::from("markers_dir is empty")));
    }
    entry.agent = sanitize_agent_slug(&entry.agent);
    entry.session_id = entry.session_id.trim().to_owned();
    if entry.session_id.is_empty() {
        return Err(ProviderError::Config(String::from("session_id is empty")));
    }
    if entry.updated_at <= 0 {
        entry.updated_at = now_timestamp_ms();
    }
    if entry.state != SessionState::Confirm {
        entry.attention_reason = None;
    }

    let target = marker_file_path(markers_dir, &entry.agent, &entry.session_id);
    let mut encoded = serde_json::to_vec(&entry)?;
    encoded.push(b'\n');
    write_atomic_mode(&target, &encoded, 0o600)?;
    Ok(target)
}

/// 读取指定 `(agent, session_id)` 的标记文件。
pub fn read_marker(markers_dir: &Path, agent: &str, session_id: &str) -> Option<MarkerEntry> {
    let path = marker_file_path(markers_dir, agent, session_id);
    let (entry, _) = read_marker_file(&path, agent)?;
    Some(entry)
}

/// 读取单个标记 JSON 文件，必要时用目录名回填 `agent`、用文件 `mtime` 回填缺失时间戳。
pub fn read_marker_file(path: &Path, fallback_agent_dir: &str) -> Option<(MarkerEntry, TimestampMs)> {
    let meta = fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let mtime_ms = file_mtime_ms(&meta);
    let raw = fs::read(path).ok()?;
    if raw.is_empty() {
        return None;
    }

    // 若 JSON 缺少 updated_at，先尝试补齐再反序列化，避免因缺失字段丢弃有效插件信号。
    let mut entry: MarkerEntry = match serde_json::from_slice(&raw) {
        Ok(e) => e,
        Err(_) => {
            let mut val: serde_json::Value = serde_json::from_slice(&raw).ok()?;
            let obj = val.as_object_mut()?;
            if !obj.contains_key("updated_at") {
                obj.insert(
                    String::from("updated_at"),
                    serde_json::Value::from(mtime_ms.max(1)),
                );
            }
            serde_json::from_value(val).ok()?
        }
    };

    entry.agent = sanitize_agent_slug(&entry.agent);
    if entry.agent == "unknown" && !fallback_agent_dir.trim().is_empty() {
        entry.agent = sanitize_agent_slug(fallback_agent_dir);
    }
    entry.session_id = entry.session_id.trim().to_owned();
    if entry.session_id.is_empty() {
        return None;
    }
    if entry.updated_at <= 0 {
        entry.updated_at = mtime_ms;
    }
    Some((entry, mtime_ms))
}

/// 扫描全部原生与 WSL 跨边界标记目录，按 `(agent, session_id)` 保留最新 `updated_at` 去重。
pub fn read_all_markers(roots: &[MarkerRoot]) -> Vec<MarkerWithMeta> {
    read_markers_filtered(roots, None)
}

/// 只读取指定代理的标记目录，供来源事件触发的单代理刷新使用。
pub fn read_markers_for_agent(roots: &[MarkerRoot], agent: &str) -> Vec<MarkerWithMeta> {
    let wanted = sanitize_agent_slug(agent);
    read_markers_filtered(roots, Some(wanted.as_str()))
}

fn read_markers_filtered(roots: &[MarkerRoot], agent_filter: Option<&str>) -> Vec<MarkerWithMeta> {
    let mut best: HashMap<(String, String), MarkerWithMeta> = HashMap::with_capacity(32);

    for root in roots {
        let Ok(agent_dirs) = fs::read_dir(&root.dir) else {
            continue;
        };
        for agent_entry in agent_dirs.flatten() {
            let agent_path = agent_entry.path();
            if !fs::metadata(&agent_path).is_ok_and(|m| m.is_dir()) {
                continue;
            }
            let dir_name = agent_entry.file_name().to_string_lossy().into_owned();
            if agent_filter.is_some_and(|wanted| sanitize_agent_slug(&dir_name) != wanted) {
                continue;
            }
            let Ok(files) = fs::read_dir(&agent_path) else {
                continue;
            };
            for file_entry in files.flatten() {
                let fname = file_entry.file_name();
                let Some(fname_str) = fname.to_str() else {
                    continue;
                };
                if !fname_str.ends_with(".json") || fname_str.contains(".tmp.") {
                    continue;
                }
                let fpath = file_entry.path();
                let Some((entry, mtime_ms)) = read_marker_file(&fpath, &dir_name) else {
                    continue;
                };
                let key = (entry.agent.clone(), entry.session_id.clone());
                let replace = match best.get(&key) {
                    Some(prev) => entry.updated_at > prev.entry.updated_at,
                    None => true,
                };
                if replace {
                    best.insert(
                        key,
                        MarkerWithMeta {
                            entry,
                            cross_boundary: root.cross_boundary,
                            file_mtime_ms: mtime_ms,
                        },
                    );
                }
            }
        }
    }

    best.into_values().collect()
}

/// 删除单个标记文件（用于自检探针清理）。
pub fn remove_marker(markers_dir: &Path, agent: &str, session_id: &str) -> Result<(), ProviderError> {
    let path = marker_file_path(markers_dir, agent, session_id);
    match fs::remove_file(&path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(source) => Err(ProviderError::Io { path, source }),
    }
}

/// 清理超过 `max_age`（默认 24 小时）的过期或损坏标记文件，返回清理个数。
pub fn prune_stale_markers(markers_dir: &Path, max_age: Duration, now_ms: TimestampMs) -> usize {
    let max_age_ms = i64::try_from(max_age.as_millis()).unwrap_or(i64::MAX);
    let mut removed = 0_usize;
    let Ok(agent_dirs) = fs::read_dir(markers_dir) else {
        return 0;
    };
    for agent_entry in agent_dirs.flatten() {
        let agent_path = agent_entry.path();
        if !fs::metadata(&agent_path).is_ok_and(|m| m.is_dir()) {
            continue;
        }
        let dir_name = agent_entry.file_name().to_string_lossy().into_owned();
        let Ok(files) = fs::read_dir(&agent_path) else {
            continue;
        };
        for file_entry in files.flatten() {
            let fname = file_entry.file_name();
            let Some(fname_str) = fname.to_str() else {
                continue;
            };
            if !fname_str.ends_with(".json") || fname_str.contains(".tmp.") {
                continue;
            }
            let fpath = file_entry.path();
            let ts_ms = match read_marker_file(&fpath, &dir_name) {
                Some((entry, _)) => entry.updated_at,
                None => fs::metadata(&fpath).map_or(0, |m| file_mtime_ms(&m)),
            };
            if ts_ms > 0
                && now_ms.saturating_sub(ts_ms) > max_age_ms
                && fs::remove_file(&fpath).is_ok()
            {
                removed += 1;
            }
        }
    }
    removed
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use core_types::session::{MarkerEntry, SessionState, StateConfidence};

    use super::{
        marker_file_path, prune_stale_markers, read_all_markers, read_marker, write_marker_atomic,
    };
    use crate::config::MarkerRoot;

    #[test]
    fn marker_atomic_write_dedup_and_stale_pruning() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let native = dir.path().join("native");
        let wsl = dir.path().join("wsl");

        let now_ms = 1_765_700_000_000_i64;
        let path = marker_file_path(&native, "Claude", "sess-1");
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .ok_or("missing stem")?;
        assert_eq!(stem.len(), 16);

        write_marker_atomic(
            &native,
            MarkerEntry {
                agent: String::from("Claude"),
                session_id: String::from("sess-1"),
                parent_session_id: None,
                state: SessionState::Working,
                confidence: StateConfidence::Exact,
                attention_reason: Some(String::from("should be cleared")),
                display_name: Some(String::from("proj")),
                message: Some(String::from("重构")),
                last_assistant_message: None,
                cwd: Some(String::from("/proj")),
                pid: Some(1234),
                source: Some(String::from("claude-hook")),
                updated_at: now_ms - 5_000,
                pending_approvals: 0,
                stop_fully_idle: false,
                waiting_background: false,
            },
        )?;
        let read_back = read_marker(&native, "claude", "sess-1").ok_or("missing marker")?;
        assert!(read_back.attention_reason.is_none());

        // WSL 跨边界副本时间戳更新时应胜出。
        write_marker_atomic(
            &wsl,
            MarkerEntry {
                agent: String::from("claude"),
                session_id: String::from("sess-1"),
                parent_session_id: None,
                state: SessionState::Confirm,
                confidence: StateConfidence::Exact,
                attention_reason: Some(String::from("等待命令审批")),
                display_name: Some(String::from("proj")),
                message: None,
                last_assistant_message: None,
                cwd: None,
                pid: Some(99),
                source: Some(String::from("claude-hook")),
                updated_at: now_ms,
                pending_approvals: 1,
                stop_fully_idle: false,
                waiting_background: false,
            },
        )?;

        let all = read_all_markers(&[
            MarkerRoot {
                dir: native.clone(),
                cross_boundary: false,
            },
            MarkerRoot {
                dir: wsl,
                cross_boundary: true,
            },
        ]);
        assert_eq!(all.len(), 1);
        let top = all.first().ok_or("empty")?;
        assert_eq!(top.entry.state, SessionState::Confirm);
        assert!(top.cross_boundary);

        let pruned = prune_stale_markers(
            &native,
            Duration::from_secs(3_600),
            now_ms + 25 * 3_600 * 1_000,
        );
        assert_eq!(pruned, 1);
        Ok(())
    }
}
