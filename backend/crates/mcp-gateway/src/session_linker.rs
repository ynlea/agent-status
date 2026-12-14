use std::path::Path;

use core_types::mcp::McpLinkConfidence;
use core_types::session::SessionState;
use foldhash::{HashSet, HashSetExt};

use crate::tokens::canonical_monitor_agent_slug;

/// 监测引擎采集到的单条编程代理会话候选，供本地 MCP 网关做 5 级保守会话关联。
#[derive(Debug, Clone)]
pub struct AgentSessionCandidate {
    pub session_id: String,
    pub agent: String,
    pub display_name: String,
    pub state: SessionState,
    pub cwd: String,
    pub parent_session_id: String,
    pub owner_pid: u32,
    pub updated_at_ms: i64,
    pub started_at_ms: Option<i64>,
}

/// 来自 MCP 网关握手或工具调用的关联线索。
#[derive(Debug, Clone, Default)]
pub struct SessionLinkRequest {
    pub explicit_session_id: String,
    pub client_kind: String,
    pub client_name: String,
    pub project_root: String,
    pub tool_arg_paths: Vec<String>,
    pub peer_pid: u32,
    pub peer_ancestors: Vec<u32>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SessionLinkResult {
    pub session_id: String,
    pub name: String,
    pub state: String,
    pub agent: String,
    pub cwd: String,
    pub confidence: Option<McpLinkConfidence>,
    pub reason: String,
}

impl SessionLinkResult {
    pub fn is_linked(&self) -> bool {
        !self.session_id.trim().is_empty()
    }
}

/// 分层保守会话关联匹配（仅在根会话集合内匹配，避免主会话+子代理折叠触发多候选歧义）：
/// - Tier 0: 显式传入 `X-Agent-Session-ID` -> `exact`
/// - Tier 1: 回环 TCP 对端 PID / 祖先链匹配 `owner_pid` -> `exact`
/// - Tier 2a/2b: 工具参数路径 / 绑定项目根目录最长前缀匹配 `cwd` -> `exact`
/// - Tier 3: 同客户端当前唯一 `working`（或 `confirm`）会话 -> `inferred`
/// - Tier 4: 同客户端当前唯一活跃非空闲会话 -> `inferred`
pub fn match_agent_session(
    req: &SessionLinkRequest,
    candidates: &[AgentSessionCandidate],
) -> SessionLinkResult {
    let explicit_id = req.explicit_session_id.trim();
    if !explicit_id.is_empty() {
        for cand in candidates {
            if cand.session_id.trim() == explicit_id {
                return result_from_candidate(cand, McpLinkConfidence::Exact, "explicit");
            }
        }
        return SessionLinkResult {
            session_id: explicit_id.to_owned(),
            confidence: Some(McpLinkConfidence::Exact),
            reason: String::from("explicit"),
            ..SessionLinkResult::default()
        };
    }

    if candidates.is_empty() {
        return SessionLinkResult::default();
    }

    let roots: Vec<&AgentSessionCandidate> = candidates
        .iter()
        .filter(|c| !c.session_id.trim().is_empty() && c.parent_session_id.trim().is_empty())
        .collect();
    if roots.is_empty() {
        return SessionLinkResult::default();
    }

    let agent_slug = resolve_requested_monitor_agent_slug(&req.client_kind, &req.client_name);
    let mut pool: Vec<&AgentSessionCandidate> = if let Some(ref slug) = agent_slug {
        let same: Vec<&AgentSessionCandidate> = roots
            .into_iter()
            .filter(|c| canonical_monitor_agent_slug(&c.agent).as_deref() == Some(slug.as_str()))
            .collect();
        if same.is_empty() {
            return SessionLinkResult::default();
        }
        same
    } else {
        roots
    };

    // Tier 1: Peer PID / 祖先进程链匹配
    let mut pid_mismatched_all = false;
    if let Some(pid_set) = build_pid_set(req.peer_pid, &req.peer_ancestors) {
        let mut pid_hits = Vec::with_capacity(pool.len());
        let mut unknown_pid = Vec::with_capacity(pool.len());
        for cand in &pool {
            if cand.owner_pid > 1 {
                if pid_set.contains(&cand.owner_pid) {
                    pid_hits.push(*cand);
                }
            } else {
                unknown_pid.push(*cand);
            }
        }
        if pid_hits.len() == 1 {
            if let Some(&hit) = pid_hits.first() {
                return result_from_candidate(hit, McpLinkConfidence::Exact, "pid");
            }
        }
        if pid_hits.len() > 1 {
            pool = pid_hits;
        } else if !unknown_pid.is_empty() {
            pool = unknown_pid;
        } else {
            pid_mismatched_all = true;
        }
    }

    // Tier 2a: 工具参数中携带的路径线索
    if !req.tool_arg_paths.is_empty() {
        let hits = match_candidates_by_paths(&pool, &req.tool_arg_paths, false);
        if hits.len() == 1 {
            if let Some(&hit) = hits.first() {
                return result_from_candidate(hit, McpLinkConfidence::Exact, "path");
            }
        } else if hits.len() > 1 {
            pool = hits;
            pid_mismatched_all = false;
        }
    }

    // 连接进程与全部候选均带有明确且互不交叠的 PID 时，不再落入项目根或唯一活跃兜底。
    if pid_mismatched_all {
        return SessionLinkResult::default();
    }

    // Tier 2b: 已绑定项目的本机工作区根目录
    let root_trimmed = req.project_root.trim();
    if !root_trimmed.is_empty() {
        let root_slice = [root_trimmed.to_owned()];
        let hits = match_candidates_by_paths(&pool, &root_slice, true);
        if hits.len() == 1 {
            if let Some(&hit) = hits.first() {
                return result_from_candidate(hit, McpLinkConfidence::Exact, "path");
            }
        } else if hits.len() > 1 {
            pool = hits;
        }
    }

    // 未知客户端标识绝不跨代理做模糊状态猜测
    if agent_slug.is_none() {
        return SessionLinkResult::default();
    }

    // Tier 3: 同客户端唯一 working，其次唯一 confirm；并存多个时不硬猜
    let working: Vec<&AgentSessionCandidate> = pool
        .iter()
        .copied()
        .filter(|c| c.state == SessionState::Working)
        .collect();
    if working.len() == 1 {
        if let Some(&hit) = working.first() {
            return result_from_candidate(hit, McpLinkConfidence::Inferred, "working");
        }
    }
    if working.len() > 1 {
        return SessionLinkResult::default();
    }

    let confirm: Vec<&AgentSessionCandidate> = pool
        .iter()
        .copied()
        .filter(|c| c.state == SessionState::Confirm)
        .collect();
    if confirm.len() == 1 {
        if let Some(&hit) = confirm.first() {
            return result_from_candidate(hit, McpLinkConfidence::Inferred, "working");
        }
    }
    if confirm.len() > 1 {
        return SessionLinkResult::default();
    }

    // Tier 4: 当前同客户端唯一活跃非空闲会话
    let active: Vec<&AgentSessionCandidate> = pool
        .iter()
        .copied()
        .filter(|c| c.state != SessionState::Idle)
        .collect();
    if active.len() == 1 {
        if let Some(&hit) = active.first() {
            return result_from_candidate(hit, McpLinkConfidence::Inferred, "unique_active");
        }
    }

    SessionLinkResult::default()
}

fn resolve_requested_monitor_agent_slug(client_kind: &str, client_name: &str) -> Option<String> {
    canonical_monitor_agent_slug(client_kind).or_else(|| canonical_monitor_agent_slug(client_name))
}

fn result_from_candidate(
    cand: &AgentSessionCandidate,
    confidence: McpLinkConfidence,
    reason: &str,
) -> SessionLinkResult {
    let mut name = cand.display_name.trim().to_owned();
    if name.is_empty() && !cand.cwd.trim().is_empty() {
        let trimmed = cand.cwd.trim().trim_end_matches(['/', '\\']);
        if let Some(base) = Path::new(trimmed).file_name().and_then(|s| s.to_str()) {
            name = base.to_owned();
        }
    }
    let state_str = match cand.state {
        SessionState::Confirm => "confirm",
        SessionState::Working => "working",
        SessionState::Done => "done",
        SessionState::Idle => "idle",
    };
    SessionLinkResult {
        session_id: cand.session_id.trim().to_owned(),
        name,
        state: state_str.to_owned(),
        agent: cand.agent.trim().to_owned(),
        cwd: cand.cwd.trim().to_owned(),
        confidence: Some(confidence),
        reason: reason.to_owned(),
    }
}

fn build_pid_set(peer_pid: u32, ancestors: &[u32]) -> Option<HashSet<u32>> {
    if peer_pid <= 1 && ancestors.is_empty() {
        return None;
    }
    let mut set = HashSet::with_capacity(ancestors.len() + 1);
    if peer_pid > 1 {
        set.insert(peer_pid);
    }
    for &p in ancestors {
        if p > 1 {
            set.insert(p);
        }
    }
    (!set.is_empty()).then_some(set)
}

fn match_candidates_by_paths<'a>(
    pool: &[&'a AgentSessionCandidate],
    raw_paths: &[String],
    allow_reverse: bool,
) -> Vec<&'a AgentSessionCandidate> {
    let norm_paths: Vec<String> = raw_paths
        .iter()
        .filter_map(|rp| normalize_fs_path_for_match(rp))
        .collect();
    if norm_paths.is_empty() {
        return Vec::new();
    }

    let mut best_score = 0_usize;
    let mut best: Vec<&'a AgentSessionCandidate> = Vec::new();
    for &cand in pool {
        let Some(cwd) = normalize_fs_path_for_match(&cand.cwd) else {
            continue;
        };
        let mut cand_score = 0_usize;
        for p in &norm_paths {
            let score = path_match_score(p, &cwd, allow_reverse);
            if score > cand_score {
                cand_score = score;
            }
        }
        if cand_score == 0 {
            continue;
        }
        if cand_score > best_score {
            best_score = cand_score;
            best.clear();
            best.push(cand);
        } else if cand_score == best_score {
            best.push(cand);
        }
    }
    best
}

fn path_match_score(target_path: &str, session_cwd: &str, allow_reverse: bool) -> usize {
    if target_path == session_cwd {
        return session_cwd.len().saturating_add(10_000);
    }
    if is_sub_path_normalized(target_path, session_cwd) {
        return session_cwd.len();
    }
    if allow_reverse && is_sub_path_normalized(session_cwd, target_path) {
        return target_path.len();
    }
    0
}

pub fn is_sub_path_normalized(child: &str, parent: &str) -> bool {
    if parent == "/" {
        return child.starts_with('/');
    }
    let Some(rest) = child.strip_prefix(parent) else {
        return false;
    };
    rest.starts_with('/')
}

pub fn normalize_fs_path_for_match(raw: &str) -> Option<String> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let lower = s.to_ascii_lowercase();
    if lower.starts_with("http://") || lower.starts_with("https://") {
        return None;
    }
    let stripped = if let Some(file_rest) = s.strip_prefix("file://") {
        file_rest
    } else {
        s
    };
    let bytes = stripped.as_bytes();
    let is_win_drive = bytes.len() >= 2
        && bytes.first().copied().is_some_and(|b| b.is_ascii_alphabetic())
        && bytes.get(1) == Some(&b':');
    let is_unix_abs = stripped.starts_with('/');
    let is_unc = stripped.starts_with(r"\\");
    if !is_unix_abs && !is_win_drive && !is_unc {
        return None;
    }
    let mut normalized = stripped.replace('\\', "/");
    if !is_unc {
        while normalized.contains("//") {
            normalized = normalized.replace("//", "/");
        }
    }
    if normalized.len() > 1 {
        let trimmed_end = normalized.trim_end_matches('/');
        if trimmed_end.is_empty() {
            normalized = String::from("/");
        } else {
            normalized = trimmed_end.to_owned();
        }
    }
    if cfg!(windows) || is_win_drive || is_unc {
        normalized = normalized.to_ascii_lowercase();
    }
    Some(normalized)
}

const PATH_ARG_KEYS: &[&str] = &[
    "cwd",
    "workdir",
    "working_dir",
    "workingdir",
    "project_path",
    "projectpath",
    "project_root",
    "projectroot",
    "workspace",
    "workspace_path",
    "workspacepath",
    "workspace_root",
    "workspaceroot",
    "root",
    "root_path",
    "rootpath",
    "repo",
    "repo_path",
    "repopath",
    "path",
    "file_path",
    "filepath",
    "target_file",
    "targetfile",
    "absolute_path",
    "absolutepath",
    "dir",
    "directory",
    "directory_path",
    "directorypath",
    "search_path",
    "searchpath",
    "folder",
    "uri",
];

/// 从工具调用 JSON 参数中提取顶层及一层嵌套的本机绝对路径线索，供自动项目挂载与会话关联使用。
pub fn extract_paths_from_tool_args(args: &serde_json::Map<String, serde_json::Value>) -> Vec<String> {
    if args.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut seen: HashSet<String> = HashSet::with_capacity(4);
    collect_paths_from_map(args, &mut out, &mut seen);
    for val in args.values() {
        if let Some(nested) = val.as_object() {
            collect_paths_from_map(nested, &mut out, &mut seen);
        }
    }
    out
}

fn collect_paths_from_map(
    map: &serde_json::Map<String, serde_json::Value>,
    out: &mut Vec<String>,
    seen: &mut HashSet<String>,
) {
    for (k, v) in map {
        let key = k.trim().to_ascii_lowercase();
        if !PATH_ARG_KEYS.contains(&key.as_str()) {
            continue;
        }
        match v {
            serde_json::Value::String(s) => {
                if let Some(np) = normalize_fs_path_for_match(s) {
                    if seen.insert(np) {
                        out.push(s.clone());
                    }
                }
            }
            serde_json::Value::Array(items) => {
                for item in items {
                    if let Some(s) = item.as_str() {
                        if let Some(np) = normalize_fs_path_for_match(s) {
                            if seen.insert(np) {
                                out.push(s.to_owned());
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }
}

/// 读取指定进程号的工作目录（Linux 通过 `/proc/<pid>/cwd` 纯安全读取）。
pub fn read_process_cwd(pid: u32) -> Option<String> {
    if pid <= 1 {
        return None;
    }
    #[cfg(target_os = "linux")]
    {
        let link = std::fs::read_link(format!("/proc/{pid}/cwd")).ok()?;
        link.to_str().map(str::to_owned)
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}
