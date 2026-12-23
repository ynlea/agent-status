//! 统一多通道状态协调引擎：原子标记融合、Codex 审批/rollout 双轨合并、Antigravity 数据库后台任务校准、子代理折叠与 MCP PID 候选缓存。

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use core_types::command::AgentStatusMode;
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::session::{MarkerEntry, Session, SessionState, StateConfidence};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use tokio::sync::mpsc;

use crate::agents::antigravity::{
    load_antigravity_meta_across_roots, AntigravityConvMeta,
};
use crate::codex_watcher::{scan_codex_with_meta, CodexFileSourceMulti, CodexRolloutSnapshot};
use crate::config::{MonitorConfig, SharedMonitorConfig};
use crate::liveness::{
    enforce_inferred_semantics, reconcile_marker, MARKER_NATIVE_WORKING_TTL_MS,
};
use crate::markers::{
    prune_stale_markers, read_all_markers, read_markers_for_agent, MarkerWithMeta,
};
use crate::state_providers::{
    is_dsh_session_file_name, scan_cline_family_states, scan_dsh_structured_states,
    scan_passive_agent_states, StateScanCache,
};
use crate::summary::{choose_preferred_session_title, prefer_message};
use crate::usage_common::SqliteFingerprint;
use crate::{CODING_AGENT_CATALOG, ProviderError};

const EXACT_CWD_SUPPRESS_WINDOW_MS: i64 = 15 * 60 * 1_000;
const LINK_CANDIDATE_CACHE_TTL_MS: i64 = 1_500;

/// MCP 对端套接字关联所用的本地活跃会话 PID 候选记录。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinkCandidate {
    pub agent: String,
    pub session_id: String,
    pub state: SessionState,
    pub owner_pid: u32,
    pub cwd: String,
}

/// 融合 Codex 钩子标记与 `rollout-*.jsonl` 尾扫结果（解决 Codex 无 `PermissionResolved` 钩子的审批解除竞态）。
pub fn fuse_codex_signals(
    markers: &[MarkerWithMeta],
    rollouts: &[CodexRolloutSnapshot],
    machine_id: &str,
) -> Vec<Session> {
    let mut matched_marker_indices = HashSet::with_capacity(markers.len());
    let mut out = Vec::with_capacity(rollouts.len() + markers.len());

    for r in rollouts {
        let mut best_marker: Option<(usize, &MarkerEntry)> = None;
        for (idx, mw) in markers.iter().enumerate() {
            let m = &mw.entry;
            let is_match = m.session_id == r.session.session_id
                || (!r.thread_id.is_empty() && m.session_id == r.thread_id)
                || (m.session_id.len() >= 8 && r.session.session_id.ends_with(&m.session_id));
            if is_match {
                let pick = match best_marker {
                    None => true,
                    Some((_, prev)) => m.updated_at > prev.updated_at,
                };
                if pick {
                    best_marker = Some((idx, m));
                }
            }
        }

        let mut merged = r.session.clone();
        if let Some((m_idx, m)) = best_marker {
            matched_marker_indices.insert(m_idx);

            // Codex v0.122+ 仅发 PermissionRequest 不发 PermissionResolved；若 rollout 在审批后产出工具输出则立即切回 working。
            let rollout_resolved_confirm =
                m.state == SessionState::Confirm && r.last_tool_output_ms > m.updated_at;

            if rollout_resolved_confirm {
                merged.state = SessionState::Working;
                merged.attention_reason = None;
                merged.updated_at_ms = merged.updated_at_ms.max(r.last_tool_output_ms);
            } else if m.updated_at > merged.updated_at_ms {
                merged.state = m.state;
                merged.attention_reason = if m.state == SessionState::Confirm {
                    m.attention_reason.clone()
                } else {
                    None
                };
                merged.updated_at_ms = m.updated_at;
            }

            if merged.cwd.is_none() {
                merged.cwd = m.cwd.clone();
            }
            if merged.parent_session_id.is_none() {
                merged.parent_session_id = m
                    .parent_session_id
                    .clone()
                    .filter(|p| p != &merged.session_id);
            }
            if let Some(ref mm) = m.message {
                let prev = merged.message.as_deref().unwrap_or("");
                let chosen = prefer_message(prev, mm);
                if !chosen.is_empty() {
                    merged.message = Some(chosen);
                }
            }
            if merged.last_assistant_message.is_none() {
                merged.last_assistant_message = m.last_assistant_message.clone();
            }
        }
        out.push(merged);
    }

    // 保留尚未落盘 rollout 的全新 Codex 钩子标记。
    for (idx, mw) in markers.iter().enumerate() {
        if !matched_marker_indices.contains(&idx) {
            out.push(marker_to_session(&mw.entry, machine_id));
        }
    }

    out
}

/// 融合 Antigravity `conversation_summaries.db` 元数据与后台任务状态校准。
pub fn reconcile_antigravity_sessions(
    sessions: &mut [Session],
    markers_by_sid: &HashMap<String, MarkerEntry>,
    meta_map: &HashMap<String, AntigravityConvMeta>,
    now_ms: TimestampMs,
) {
    for sess in sessions.iter_mut() {
        if sess.agent != "antigravity" {
            continue;
        }
        let Some(meta) = meta_map.get(&sess.session_id) else {
            continue;
        };

        if !meta.parent_conversation_id.is_empty()
            && meta.parent_conversation_id != sess.session_id
        {
            sess.parent_session_id = Some(meta.parent_conversation_id.clone());
        }
        if sess.cwd.is_none() && !meta.cwd.is_empty() {
            sess.cwd = Some(meta.cwd.clone());
        }

        let is_subagent = sess
            .parent_session_id
            .as_deref()
            .is_some_and(|p| !p.is_empty());
        if is_subagent {
            if !meta.agent_name.is_empty() {
                sess.display_name = meta.agent_name.clone();
            }
        } else {
            let cur_msg = sess.message.as_deref().unwrap_or("");
            let preferred = choose_preferred_session_title(cur_msg, &meta.title, 48);
            if !preferred.is_empty() {
                sess.message = Some(preferred);
            }
        }

        let upper_status = meta.status.to_ascii_uppercase();
        let status_active = upper_status.contains("RUNNING")
            || upper_status.contains("ACTIVE")
            || upper_status.contains("EXECUTING");
        let status_idle_or_done = upper_status.contains("IDLE")
            || upper_status.contains("COMPLETED")
            || upper_status.contains("DONE");

        let db_active = !meta.killed && (meta.not_fully_idle || status_active);
        let db_fresh = meta.last_modified_ms > 0
            && now_ms.saturating_sub(meta.last_modified_ms) <= MARKER_NATIVE_WORKING_TTL_MS;
        let sess_fresh =
            now_ms.saturating_sub(sess.updated_at_ms) <= MARKER_NATIVE_WORKING_TTL_MS;

        if sess.confidence == StateConfidence::Inferred {
            if meta.killed {
                sess.state = SessionState::Idle;
            } else if db_active && db_fresh {
                sess.state = SessionState::Working;
            }
            enforce_inferred_semantics(&mut sess.state, sess.confidence, &mut sess.attention_reason);
        } else {
            let marker = markers_by_sid.get(&sess.session_id);
            match sess.state {
                SessionState::Done => {
                    // ProtoJSON 省略默认值 false 时 stop_fully_idle 为 false；若数据库显示后台任务仍在跑则回调为 working。
                    let stop_confirmed_idle = marker.is_some_and(|m| m.stop_fully_idle);
                    if !stop_confirmed_idle && db_active && db_fresh && sess_fresh {
                        sess.state = SessionState::Working;
                        sess.attention_reason = None;
                    }
                }
                SessionState::Working => {
                    if meta.killed && meta.last_modified_ms > sess.updated_at_ms {
                        sess.state = SessionState::Idle;
                        sess.attention_reason = None;
                    } else if marker.is_some_and(|m| m.waiting_background)
                        && meta.has_not_fully_idle_col
                        && !meta.not_fully_idle
                        && status_idle_or_done
                        && meta.last_modified_ms > sess.updated_at_ms
                    {
                        sess.state = SessionState::Done;
                        sess.attention_reason = None;
                    }
                }
                _ => {}
            }
        }
    }
}

/// 通用子代理状态折叠：将所有直属子会话最高优先级状态、待确认原因与最新活跃时间折叠到根会话，保留子行并按 `(agent, session_id)` 稳定排序。
pub fn fold_subagent_states(sessions: &mut [Session]) {
    let mut children_by_parent: HashMap<(String, String), Vec<usize>> =
        HashMap::with_capacity(sessions.len() / 4);

    for (idx, sess) in sessions.iter().enumerate() {
        if let Some(ref parent_id) = sess.parent_session_id {
            if !parent_id.is_empty() && parent_id != &sess.session_id {
                children_by_parent
                    .entry((sess.agent.to_ascii_lowercase(), parent_id.clone()))
                    .or_default()
                    .push(idx);
            }
        }
    }

    let snapshot_copy: Vec<Session> = sessions.to_vec();
    for root in sessions.iter_mut() {
        let is_root = root
            .parent_session_id
            .as_deref()
            .map_or(true, str::is_empty);
        if !is_root {
            continue;
        }
        let key = (root.agent.to_ascii_lowercase(), root.session_id.clone());
        let Some(child_indices) = children_by_parent.get(&key) else {
            continue;
        };

        let mut best_state = root.state;
        let mut confirm_reason = if root.state == SessionState::Confirm {
            root.attention_reason.clone()
        } else {
            None
        };
        let mut max_updated = root.updated_at_ms;
        let mut first_child_name: Option<String> = None;

        for &cidx in child_indices {
            let Some(child) = snapshot_copy.get(cidx) else {
                continue;
            };
            if child.state > best_state {
                best_state = child.state;
                if child.state == SessionState::Confirm {
                    confirm_reason = child.attention_reason.clone();
                }
            } else if child.state == SessionState::Confirm
                && best_state == SessionState::Confirm
                && confirm_reason.is_none()
            {
                confirm_reason = child.attention_reason.clone();
            }
            if child.updated_at_ms > max_updated {
                max_updated = child.updated_at_ms;
            }
            if first_child_name.is_none() && !child.display_name.trim().is_empty() {
                first_child_name = Some(child.display_name.clone());
            }
        }

        root.state = best_state;
        root.attention_reason = if best_state == SessionState::Confirm {
            confirm_reason
        } else {
            None
        };
        root.updated_at_ms = max_updated;
        if root.message.as_deref().map(str::trim).unwrap_or("").is_empty() {
            if let Some(cname) = first_child_name {
                root.message = Some(format!("子任务: {cname}"));
            }
        }
    }

    sessions.sort_by(|a, b| {
        a.agent
            .cmp(&b.agent)
            .then_with(|| a.session_id.cmp(&b.session_id))
    });
}

/// 生成状态快照摘要签名，供快路径变化检测与防抖去重使用。
pub fn sessions_digest(sessions: &[Session]) -> String {
    let mut out = String::with_capacity(sessions.len().saturating_mul(64));
    for s in sessions {
        out.push_str(&s.agent);
        out.push('|');
        out.push_str(&s.session_id);
        out.push('|');
        out.push_str(s.state.as_str());
        out.push('|');
        out.push_str(match s.confidence {
            StateConfidence::Exact => "exact",
            StateConfidence::Inferred => "inferred",
        });
        out.push('|');
        if let Some(ref r) = s.attention_reason {
            out.push_str(r);
        }
        out.push('|');
        if let Some(ref p) = s.parent_session_id {
            out.push_str(p);
        }
        out.push('|');
        if let Some(ref m) = s.message {
            out.push_str(m);
        }
        out.push('\n');
    }
    out
}

fn marker_to_session(m: &MarkerEntry, machine_id: &str) -> Session {
    let display_name = m
        .display_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            m.cwd
                .as_deref()
                .and_then(|c| Path::new(c).file_name().and_then(|n| n.to_str()))
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
        })
        .unwrap_or_else(|| m.session_id.chars().take(24).collect());

    Session {
        machine_id: machine_id.to_owned(),
        machine_name: None,
        agent: m.agent.clone(),
        session_id: m.session_id.clone(),
        display_name,
        state: m.state,
        confidence: m.confidence,
        attention_reason: if m.state == SessionState::Confirm {
            m.attention_reason.clone()
        } else {
            None
        },
        message: m.message.clone(),
        cwd: m.cwd.clone(),
        last_assistant_message: m.last_assistant_message.clone(),
        parent_session_id: m
            .parent_session_id
            .clone()
            .filter(|p| !p.is_empty() && p != &m.session_id),
        source: m.source.clone(),
        updated_at_ms: m.updated_at,
        started_at_ms: None,
        real_usage: 0,
    }
}

fn merge_session_meta(dst: &mut Session, src: &Session) {
    if dst.cwd.is_none() {
        dst.cwd = src.cwd.clone();
    }
    if dst.parent_session_id.is_none() {
        dst.parent_session_id = src
            .parent_session_id
            .clone()
            .filter(|p| p != &dst.session_id);
    }
    if dst.message.is_none() {
        dst.message = src.message.clone();
    }
    if dst.last_assistant_message.is_none() {
        dst.last_assistant_message = src.last_assistant_message.clone();
    }
}

fn normalize_cwd_key(cwd: &str) -> String {
    let trimmed = cwd.trim().trim_end_matches(['/', '\\']);
    if cfg!(target_os = "windows") {
        trimmed.replace('\\', "/").to_ascii_lowercase()
    } else {
        trimmed.to_owned()
    }
}

struct StateEngineInner {
    codex_native: CodexFileSourceMulti,
    state_cache: StateScanCache,
    ag_meta_cache: HashMap<PathBuf, (SqliteFingerprint, HashMap<String, AntigravityConvMeta>)>,
    last_ag_meta_refresh_ms: TimestampMs,
    cached_ag_meta: HashMap<String, AntigravityConvMeta>,
    cached_link_candidates: (TimestampMs, Vec<LinkCandidate>),
    cached_sessions: HashMap<(String, String), Session>,
    last_prune_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum SourceKey {
    All,
    Agent(String),
    CodexPath(PathBuf),
}

/// 统一实时状态引擎（事件驱动刷新 + Codex 增量尾扫 + 低频校准）。
pub struct StateEngine {
    cfg: SharedMonitorConfig,
    inner: Mutex<StateEngineInner>,
}

impl StateEngine {
    pub fn new(cfg: SharedMonitorConfig) -> Self {
        Self {
            cfg,
            inner: Mutex::new(StateEngineInner {
                codex_native: CodexFileSourceMulti::new(),
                state_cache: StateScanCache::new(),
                ag_meta_cache: HashMap::with_capacity(8),
                last_ag_meta_refresh_ms: 0,
                cached_ag_meta: HashMap::new(),
                cached_link_candidates: (0, Vec::new()),
                cached_sessions: HashMap::with_capacity(64),
                last_prune_ms: 0,
            }),
        }
    }

    fn read_config_clone(&self) -> MonitorConfig {
        self.cfg
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    /// 执行一次完整的双频多通道状态汇聚与子代理折叠快照。
    pub fn snapshot(&self, now_ms: TimestampMs) -> Vec<Session> {
        self.snapshot_filtered(None, None, now_ms)
    }

    /// 只重新扫描指定代理的来源，并与其他代理的最近状态合并。
    pub fn snapshot_agent(&self, agent: &str, now_ms: TimestampMs) -> Vec<Session> {
        self.snapshot_filtered(Some(agent), None, now_ms)
    }

    /// 只刷新监听到的单个 Codex rollout 文件，并返回融合后的 Codex 快照。
    pub fn snapshot_codex_path(&self, path: &Path, now_ms: TimestampMs) -> Vec<Session> {
        self.snapshot_filtered(Some("codex"), Some(path), now_ms)
    }

    fn snapshot_filtered(
        &self,
        agent_filter: Option<&str>,
        codex_path: Option<&Path>,
        now_ms: TimestampMs,
    ) -> Vec<Session> {
        let cfg = self.read_config_clone();
        let machine_id = cfg.machine_id.clone();

        let marker_roots = cfg.markers_dirs();
        let raw_markers = agent_filter.map_or_else(
            || read_all_markers(&marker_roots),
            |agent| read_markers_for_agent(&marker_roots, agent),
        );
        let mut live_markers: Vec<MarkerWithMeta> = Vec::with_capacity(raw_markers.len());
        let mut ag_markers_by_sid: HashMap<String, MarkerEntry> = HashMap::new();
        let mut codex_markers: Vec<MarkerWithMeta> = Vec::new();
        let mut exact_agent_cwds: HashMap<(String, String), TimestampMs> = HashMap::new();

        for mut mw in raw_markers {
            // 忽略探针合成测试 ID。
            if matches!(mw.entry.session_id.as_str(), "unknown" | "test-sum") {
                continue;
            }
            let mode = cfg.status_agent_mode(&mw.entry.agent);
            if matches!(mode, AgentStatusMode::Off | AgentStatusMode::File) {
                continue;
            }
            if !reconcile_marker(&mut mw.entry, mw.cross_boundary, now_ms) {
                continue;
            }
            if mw.entry.confidence == StateConfidence::Exact {
                if let Some(ref cwd) = mw.entry.cwd {
                    let norm = normalize_cwd_key(cwd);
                    if !norm.is_empty() {
                        let key = (mw.entry.agent.clone(), norm);
                        let entry = exact_agent_cwds.entry(key).or_insert(0);
                        if mw.entry.updated_at > *entry {
                            *entry = mw.entry.updated_at;
                        }
                    }
                }
            }
            if mw.entry.agent == "antigravity" {
                ag_markers_by_sid.insert(mw.entry.session_id.clone(), mw.entry.clone());
            }
            if mw.entry.agent == "codex" {
                codex_markers.push(mw);
            } else {
                live_markers.push(mw);
            }
        }

        let mut result_by_key: HashMap<(String, String), Session> =
            HashMap::with_capacity(live_markers.len() + 16);

        for mw in &live_markers {
            let sess = marker_to_session(&mw.entry, &machine_id);
            result_by_key.insert((sess.agent.clone(), sess.session_id.clone()), sess);
        }

        let Ok(mut inner) = self.inner.lock() else {
            return Vec::new();
        };

        // 1. Codex 钩子 + Rollout 双轨融合
        let codex_mode = cfg.status_agent_mode("codex");
        if codex_mode != AgentStatusMode::Off
            && agent_filter.is_none_or(|agent| agent == "codex")
        {
            let rollouts = if codex_mode == AgentStatusMode::Hook {
                Vec::new()
            } else {
                let roots = cfg.status_data_roots("codex");
                let (native_roots, wsl_roots): (Vec<_>, Vec<_>) = roots
                    .into_iter()
                    .partition(|p| !p.to_string_lossy().starts_with(r"\\wsl"));
                if let Some(path) = codex_path {
                    inner.codex_native.refresh_path(path, now_ms);
                } else {
                    inner.codex_native.rescan_roots(&native_roots, now_ms);
                }
                let mut snaps = inner.codex_native.snapshot(&machine_id, now_ms);
                if codex_path.is_none() && !wsl_roots.is_empty() {
                    snaps.extend(scan_codex_with_meta(&wsl_roots, &machine_id, now_ms));
                }
                snaps
            };
            let fused = fuse_codex_signals(&codex_markers, &rollouts, &machine_id);
            for s in fused {
                result_by_key.insert((s.agent.clone(), s.session_id.clone()), s);
            }
        }

        // 2. 其余 25 个代理的结构化日志与被动推断通道
        for desc in &CODING_AGENT_CATALOG {
            if desc.slug == "codex" {
                continue;
            }
            if agent_filter.is_some_and(|agent| agent != desc.slug) {
                continue;
            }
            let mode = cfg.status_agent_mode(desc.slug);
            if matches!(mode, AgentStatusMode::Off | AgentStatusMode::Hook) {
                continue;
            }
            let roots = cfg.status_data_roots(desc.slug);
            if roots.is_empty() {
                continue;
            }

            let mut file_sessions = match desc.slug {
                "dsh" => scan_dsh_structured_states(
                    &roots,
                    &machine_id,
                    now_ms,
                    &mut inner.state_cache,
                ),
                "cline" | "roo" => scan_cline_family_states(
                    desc.slug,
                    &roots,
                    &machine_id,
                    now_ms,
                    &mut inner.state_cache,
                ),
                "kilo" => {
                    let mut combined = scan_cline_family_states(
                        "kilo",
                        &roots,
                        &machine_id,
                        now_ms,
                        &mut inner.state_cache,
                    );
                    combined.extend(scan_passive_agent_states(
                        "kilo",
                        &roots,
                        &machine_id,
                        now_ms,
                        &mut inner.state_cache,
                    ));
                    combined
                }
                _ => scan_passive_agent_states(
                    desc.slug,
                    &roots,
                    &machine_id,
                    now_ms,
                    &mut inner.state_cache,
                ),
            };

            for s in file_sessions.drain(..) {
                let key = (s.agent.clone(), s.session_id.clone());
                if let Some(existing) = result_by_key.get_mut(&key) {
                    // 已有精确标记始终胜出，被动/文件渠道仅补充缺失元数据。
                    merge_session_meta(existing, &s);
                    continue;
                }
                if s.confidence == StateConfidence::Inferred && s.agent != "antigravity" {
                    if let Some(ref cwd) = s.cwd {
                        let norm = normalize_cwd_key(cwd);
                        if let Some(&exact_ts) = exact_agent_cwds.get(&(s.agent.clone(), norm)) {
                            if now_ms.saturating_sub(exact_ts) <= EXACT_CWD_SUPPRESS_WINDOW_MS {
                                continue;
                            }
                        }
                    }
                }
                result_by_key.insert(key, s);
            }
        }

        let mut sessions: Vec<Session> = result_by_key.into_values().collect();

        // 3. Antigravity conversation_summaries.db 富化与后台任务状态校准
        let has_ag = sessions.iter().any(|s| s.agent == "antigravity");
        if has_ag {
            let unknown_ag = sessions.iter().any(|s| {
                s.agent == "antigravity" && !inner.cached_ag_meta.contains_key(&s.session_id)
            });
            let refresh_due = now_ms.saturating_sub(inner.last_ag_meta_refresh_ms) >= 30_000
                || (unknown_ag && now_ms.saturating_sub(inner.last_ag_meta_refresh_ms) >= 2_000);
            if refresh_due {
                let ag_roots = cfg.status_data_roots("antigravity");
                let mut fp_cache = std::mem::take(&mut inner.ag_meta_cache);
                let fresh = load_antigravity_meta_across_roots(&ag_roots, &mut fp_cache, now_ms);
                inner.ag_meta_cache = fp_cache;
                inner.cached_ag_meta = fresh;
                inner.last_ag_meta_refresh_ms = now_ms;
            }
            reconcile_antigravity_sessions(
                &mut sessions,
                &ag_markers_by_sid,
                &inner.cached_ag_meta,
                now_ms,
            );
        }

        // 4. 通用子代理状态折叠与稳定排序
        fold_subagent_states(&mut sessions);

        // 5. 每 10 分钟清理原生目录超过 24 小时的陈旧标记
        if now_ms.saturating_sub(inner.last_prune_ms) >= 10 * 60 * 1_000 {
            let native_dir = cfg.effective_markers_dir();
            let _pruned = prune_stale_markers(
                &native_dir,
                Duration::from_secs(24 * 3600),
                now_ms,
            );
            inner.last_prune_ms = now_ms;
        }

        if let Some(agent) = agent_filter {
            inner
                .cached_sessions
                .retain(|(cached_agent, _), _| cached_agent != agent);
            for session in sessions {
                inner.cached_sessions.insert(
                    (session.agent.clone(), session.session_id.clone()),
                    session,
                );
            }
            let mut merged: Vec<Session> = inner.cached_sessions.values().cloned().collect();
            merged.sort_by(|left, right| {
                left.agent
                    .cmp(&right.agent)
                    .then_with(|| left.session_id.cmp(&right.session_id))
            });
            merged
        } else {
            inner.cached_sessions = sessions
                .iter()
                .cloned()
                .map(|session| {
                    (
                        (session.agent.clone(), session.session_id.clone()),
                        session,
                    )
                })
                .collect();
            sessions
        }
    }

    /// 返回供 MCP 对端套接字关联使用的 `(agent, session_id, owner_pid, cwd)` 候选集（1.5 秒缓存）。
    pub fn snapshot_link_candidates(&self, now_ms: TimestampMs) -> Vec<LinkCandidate> {
        if let Ok(inner) = self.inner.lock() {
            let (cached_at, ref list) = inner.cached_link_candidates;
            if cached_at > 0 && now_ms.saturating_sub(cached_at) < LINK_CANDIDATE_CACHE_TTL_MS {
                return list.clone();
            }
        }

        let cfg = self.read_config_clone();
        let markers = read_all_markers(&cfg.markers_dirs());
        let mut pid_by_sess: HashMap<(String, String), u32> = HashMap::with_capacity(markers.len());
        let mut pid_by_cwd: HashMap<(String, String), i64> = HashMap::with_capacity(markers.len());

        for mw in &markers {
            if mw.cross_boundary {
                continue;
            }
            let Some(pid) = mw.entry.pid.filter(|p| *p > 0) else {
                continue;
            };
            pid_by_sess.insert(
                (mw.entry.agent.clone(), mw.entry.session_id.clone()),
                pid,
            );
            if let Some(ref cwd) = mw.entry.cwd {
                let norm = normalize_cwd_key(cwd);
                if !norm.is_empty() {
                    let key = (mw.entry.agent.clone(), norm);
                    let pid_i64 = i64::from(pid);
                    pid_by_cwd
                        .entry(key)
                        .and_modify(|existing| {
                            // 同一代理与工作目录下存在多个不同存活 PID 时记为 -1 避免错误归因。
                            if *existing != pid_i64 {
                                *existing = -1;
                            }
                        })
                        .or_insert(pid_i64);
                }
            }
        }

        let sessions = self.snapshot(now_ms);
        let mut candidates = Vec::with_capacity(sessions.len());
        for s in sessions {
            let mut owner_pid = pid_by_sess
                .get(&(s.agent.clone(), s.session_id.clone()))
                .copied()
                .unwrap_or(0);
            if owner_pid == 0 {
                if let Some(ref parent) = s.parent_session_id {
                    owner_pid = pid_by_sess
                        .get(&(s.agent.clone(), parent.clone()))
                        .copied()
                        .unwrap_or(0);
                }
            }
            if owner_pid == 0 {
                if let Some(ref cwd) = s.cwd {
                    let norm = normalize_cwd_key(cwd);
                    if let Some(&pid_i64) = pid_by_cwd.get(&(s.agent.clone(), norm)) {
                        if pid_i64 > 0 {
                            owner_pid = u32::try_from(pid_i64).unwrap_or(0);
                        }
                    }
                }
            }
            candidates.push(LinkCandidate {
                agent: s.agent,
                session_id: s.session_id,
                state: s.state,
                owner_pid,
                cwd: s.cwd.unwrap_or_default(),
            });
        }

        if let Ok(mut inner) = self.inner.lock() {
            inner.cached_link_candidates = (now_ms, candidates.clone());
        }
        candidates
    }

    /// 启动本地标记目录 `notify` 监听并返回有界变化通知通道（自动忽略 `.tmp.` 临时写入事件）。
    pub fn watch_native_markers(
        self: &Arc<Self>,
    ) -> Result<(RecommendedWatcher, mpsc::Receiver<SourceKey>, Arc<AtomicBool>), ProviderError> {
        let cfg = self.read_config_clone();
        let markers_dir = cfg.effective_markers_dir();
        if let Err(source) = fs::create_dir_all(&markers_dir) {
            return Err(ProviderError::Io {
                path: markers_dir,
                source,
            });
        }

        let codex_roots: Vec<PathBuf> = if cfg.file_watch_enabled()
            && !matches!(
                cfg.status_agent_mode("codex"),
                AgentStatusMode::Off | AgentStatusMode::Hook
            )
        {
            cfg.status_data_roots("codex")
                .into_iter()
                .filter(|root| !root.to_string_lossy().starts_with(r"\\wsl") && root.is_dir())
                .collect()
        } else {
            Vec::new()
        };
        let dsh_roots: Vec<PathBuf> = if !matches!(
            cfg.status_agent_mode("dsh"),
            AgentStatusMode::Off | AgentStatusMode::Hook
        ) {
            cfg.status_data_roots("dsh")
                .into_iter()
                .filter(|root| !root.to_string_lossy().starts_with(r"\\wsl") && root.is_dir())
                .collect()
        } else {
            Vec::new()
        };
        let callback_markers_dir = markers_dir.clone();
        let callback_codex_roots = codex_roots.clone();
        let callback_dsh_roots = dsh_roots.clone();
        let overflow = Arc::new(AtomicBool::new(false));
        let callback_overflow = Arc::clone(&overflow);
        let (tx, rx) = mpsc::channel::<SourceKey>(4);
        let mut watcher = notify::recommended_watcher(move |res: Result<Event, notify::Error>| {
            let Ok(event) = res else {
                return;
            };
            if matches!(event.kind, EventKind::Access(_)) {
                return;
            }
            let sources = event.paths.iter().filter_map(|path| {
                let name = path
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or("");
                if name.contains(".tmp.") {
                    return None;
                }
                if let Ok(relative) = path.strip_prefix(&callback_markers_dir) {
                    if let Some(agent) = relative.components().next() {
                        if let Some(agent) = agent.as_os_str().to_str() {
                            return Some(SourceKey::Agent(
                                core_types::common::sanitize_agent_slug(agent),
                            ));
                        }
                    }
                    return Some(SourceKey::All);
                }
                if callback_codex_roots.iter().any(|root| path.starts_with(root)) {
                    let is_rollout = path
                        .file_name()
                        .and_then(|name| name.to_str())
                        .is_some_and(|name| {
                            name.starts_with("rollout-") && name.ends_with(".jsonl")
                        });
                    return Some(if is_rollout {
                        SourceKey::CodexPath(path.to_path_buf())
                    } else {
                        SourceKey::Agent(String::from("codex"))
                    });
                }
                if callback_dsh_roots.iter().any(|root| path.starts_with(root)) {
                    return is_dsh_session_file_name(name)
                        .then(|| SourceKey::Agent(String::from("dsh")));
                }
                None
            });
            for source in sources {
                if let Err(_full) = tx.try_send(source) {
                    callback_overflow.store(true, Ordering::Release);
                    break;
                }
            }
        })
        .map_err(|err| ProviderError::Config(format!("初始化文件系统监听器失败: {err}")))?;

        watcher
            .watch(&markers_dir, RecursiveMode::Recursive)
            .map_err(|err| ProviderError::Config(format!("监听标记目录失败: {err}")))?;

        for root in &codex_roots {
            if let Err(err) = watcher.watch(root, RecursiveMode::Recursive) {
                tracing::debug!(path = %root.display(), error = %err, "监听 Codex 会话目录失败，使用低频校准");
            }
        }
        for root in &dsh_roots {
            if let Err(err) = watcher.watch(root, RecursiveMode::Recursive) {
                tracing::debug!(path = %root.display(), error = %err, "监听 DeepSeek Harness 会话目录失败，使用低频校准");
            }
        }

        Ok((watcher, rx, overflow))
    }

    /// 使用当前时钟获取快照。
    pub fn snapshot_now(&self) -> Vec<Session> {
        self.snapshot(now_timestamp_ms())
    }
}

#[cfg(test)]
mod tests {
    use core_types::session::{MarkerEntry, Session, SessionState, StateConfidence};
    use foldhash::{HashMap, HashMapExt};

    use super::{
        fold_subagent_states, fuse_codex_signals, reconcile_antigravity_sessions,
    };
    use crate::agents::antigravity::AntigravityConvMeta;
    use crate::codex_watcher::CodexRolloutSnapshot;
    use crate::markers::MarkerWithMeta;

    #[test]
    fn codex_permission_resolution_antigravity_bg_and_subagent_folding() -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = 1_765_700_000_000_i64;

        // 1. Codex PermissionRequest hook 被后续 rollout function_call_output 解除 confirm -> working
        let marker = MarkerWithMeta {
            entry: MarkerEntry {
                agent: String::from("codex"),
                session_id: String::from("thread-uuid-1234"),
                parent_session_id: None,
                state: SessionState::Confirm,
                confidence: StateConfidence::Exact,
                attention_reason: Some(String::from("等待命令审批")),
                display_name: Some(String::from("codex")),
                message: Some(String::from("执行迁移")),
                last_assistant_message: None,
                cwd: Some(String::from("/work")),
                pid: Some(100),
                source: Some(String::from("codex-hook")),
                updated_at: now_ms - 5_000,
                pending_approvals: 1,
                stop_fully_idle: false,
                waiting_background: false,
            },
            cross_boundary: false,
            file_mtime_ms: now_ms - 5_000,
        };
        let rollout = CodexRolloutSnapshot {
            session: Session {
                machine_id: String::from("m1"),
                machine_name: None,
                agent: String::from("codex"),
                session_id: String::from("2026-12-14-thread-uuid-1234"),
                display_name: String::from("work"),
                state: SessionState::Working,
                confidence: StateConfidence::Exact,
                attention_reason: None,
                message: None,
                cwd: Some(String::from("/work")),
                last_assistant_message: None,
                parent_session_id: None,
                source: Some(String::from("codex-rollout")),
                updated_at_ms: now_ms - 1_000,
                started_at_ms: None,
                real_usage: 0,
            },
            thread_id: String::from("thread-uuid-1234"),
            raw_parent_thread_id: String::new(),
            last_event_ms: now_ms - 1_000,
            last_tool_output_ms: now_ms - 1_000,
            file_mod_ms: now_ms - 1_000,
        };
        let fused = fuse_codex_signals(&[marker], &[rollout], "m1");
        assert_eq!(fused.len(), 1);
        let fsess = fused.first().ok_or("missing fused")?;
        assert_eq!(fsess.state, SessionState::Working);
        assert!(fsess.attention_reason.is_none());

        // 2. Antigravity Stop (stop_fully_idle=false) + DB not_fully_idle=true -> 回调为 working
        let mut ag_sessions = vec![Session {
            machine_id: String::from("m1"),
            machine_name: None,
            agent: String::from("antigravity"),
            session_id: String::from("ag-1"),
            display_name: String::from("ag"),
            state: SessionState::Done,
            confidence: StateConfidence::Exact,
            attention_reason: None,
            message: None,
            cwd: None,
            last_assistant_message: None,
            parent_session_id: None,
            source: Some(String::from("antigravity-hook")),
            updated_at_ms: now_ms - 10_000,
            started_at_ms: None,
            real_usage: 0,
        }];
        let mut meta_map = HashMap::new();
        meta_map.insert(
            String::from("ag-1"),
            AntigravityConvMeta {
                conversation_id: String::from("ag-1"),
                cwd: String::from("/work/ag"),
                title: String::from("执行后台构建"),
                not_fully_idle: true,
                has_not_fully_idle_col: true,
                last_modified_ms: now_ms - 2_000,
                ..AntigravityConvMeta::default()
            },
        );
        reconcile_antigravity_sessions(&mut ag_sessions, &HashMap::new(), &meta_map, now_ms);
        assert_eq!(
            ag_sessions.first().map(|s| s.state),
            Some(SessionState::Working)
        );

        // 3. 子代理折叠：子会话 confirm 应折叠到根会话
        let mut all = vec![
            Session {
                machine_id: String::from("m1"),
                machine_name: None,
                agent: String::from("claude"),
                session_id: String::from("root-1"),
                display_name: String::from("proj"),
                state: SessionState::Working,
                confidence: StateConfidence::Exact,
                attention_reason: None,
                message: None,
                cwd: None,
                last_assistant_message: None,
                parent_session_id: None,
                source: None,
                updated_at_ms: now_ms - 10_000,
                started_at_ms: None,
                real_usage: 0,
            },
            Session {
                machine_id: String::from("m1"),
                machine_name: None,
                agent: String::from("claude"),
                session_id: String::from("child-1"),
                display_name: String::from("tester"),
                state: SessionState::Confirm,
                confidence: StateConfidence::Exact,
                attention_reason: Some(String::from("等待命令审批")),
                message: None,
                cwd: None,
                last_assistant_message: None,
                parent_session_id: Some(String::from("root-1")),
                source: None,
                updated_at_ms: now_ms - 1_000,
                started_at_ms: None,
                real_usage: 0,
            },
        ];
        fold_subagent_states(&mut all);
        let root = all
            .iter()
            .find(|s| s.session_id == "root-1")
            .ok_or("missing root")?;
        assert_eq!(root.state, SessionState::Confirm);
        assert_eq!(root.attention_reason.as_deref(), Some("等待命令审批"));
        assert_eq!(root.message.as_deref(), Some("子任务: tester"));
        assert_eq!(root.updated_at_ms, now_ms - 1_000);
        Ok(())
    }
}
