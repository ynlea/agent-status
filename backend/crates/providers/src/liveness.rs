//! 进程存活校准、标记 TTL 衰减及 26 个代理的严格优先序进程匹配器。

use core_types::common::TimestampMs;
use core_types::session::{MarkerEntry, SessionState, StateConfidence};
use sys::process::is_pid_alive;

pub const MARKER_NATIVE_WORKING_TTL_MS: i64 = 45 * 60 * 1_000;
pub const MARKER_CROSS_BOUNDARY_WORKING_TTL_MS: i64 = 10 * 60 * 1_000;
pub const MARKER_CONFIRM_TTL_MS: i64 = 30 * 60 * 1_000;
pub const MARKER_DONE_TTL_MS: i64 = 10 * 60 * 1_000;
pub const SESSION_IDLE_DROP_TTL_MS: i64 = 24 * 3_600 * 1_000;

/// 按严格优先序从进程名与命令行识别所属代理（关键：`omp < pi`、`omo < opencode`、`antigravity < gemini`）。
pub fn match_process_agent(comm: &str, cmdline: &str) -> Option<&'static str> {
    let hay = format!("{comm} {cmdline}").trim().to_ascii_lowercase();
    if hay.is_empty() {
        return None;
    }

    const RULES: [(&str, &[&str]); 26] = [
        ("omp", &["oh-my-pi", "/omp", " omp", "omp.exe"]),
        ("omo", &["oh-my-opencode", "/omo", " omo", "omo.exe"]),
        ("codebuddy", &["codebuddy"]),
        ("workbuddy", &["workbuddy"]),
        (
            "antigravity",
            &["antigravity", "/agy", "\\agy", " agy", "agy.exe"],
        ),
        ("openclaw", &["openclaw", "clawdbot"]),
        ("opencode", &["opencode"]),
        ("claude", &["claude"]),
        ("codex", &["codex"]),
        ("gemini", &["gemini"]),
        ("copilot", &["copilot"]),
        ("kimi", &["kimi"]),
        ("qwen", &["qwen"]),
        ("droid", &["droid", "factory"]),
        ("grok", &["grok"]),
        ("kiro", &["kiro"]),
        ("goose", &["goose"]),
        ("hermes", &["hermes"]),
        ("kilo", &["kilo"]),
        ("roo", &["roo-cline", "roocode"]),
        ("cline", &["cline"]),
        ("amp", &["/amp", " amp", "amp.exe"]),
        ("zcode", &["zcode"]),
        ("zed", &["zed-editor", "/zed", " zed"]),
        (
            "dsh",
            &[
                "/dsh",
                " dsh",
                "deepseek-harness",
                "deepseek harness",
                "dsh-desktop",
                "dsh-cua-windows",
            ],
        ),
        (
            "pi",
            &[
                "@mariozechner/pi-coding-agent",
                "pi-coding-agent",
                "/pi",
                " pi",
                "pi.exe",
            ],
        ),
    ];

    let comm_base = comm
        .trim()
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(comm)
        .trim()
        .to_ascii_lowercase();
    let comm_stem = comm_base.strip_suffix(".exe").unwrap_or(&comm_base);

    for (slug, patterns) in RULES {
        if comm_stem == slug || patterns.iter().any(|pat| hay.contains(pat)) {
            return Some(slug);
        }
    }
    None
}

/// Lock #6 硬不变量：被动推断渠道（`StateConfidence::Inferred`）只允许在 `Working <-> Idle` 之间切换，严禁产出 `Done` 或 `Confirm`。
pub fn enforce_inferred_semantics(
    state: &mut SessionState,
    confidence: StateConfidence,
    attention_reason: &mut Option<String>,
) {
    if confidence == StateConfidence::Inferred {
        *attention_reason = None;
        if *state != SessionState::Working {
            *state = SessionState::Idle;
        }
    }
}

/// 校准单条本地标记的进程存活与 TTL 衰减；返回 `false` 表示已超过 24 小时闲置窗口应丢弃。
pub fn reconcile_marker_with_probe<F>(
    entry: &mut MarkerEntry,
    cross_boundary: bool,
    now_ms: TimestampMs,
    pid_alive_fn: F,
) -> bool
where
    F: FnOnce(u32) -> bool,
{
    // 原生标记若宿主 PID 已退出，立即将 working/confirm 回落为 idle；done 状态保留 10 分钟以便用户看到刚完成的任务。
    if !cross_boundary {
        if let Some(pid) = entry.pid.filter(|p| *p > 0) {
            if matches!(entry.state, SessionState::Working | SessionState::Confirm)
                && !pid_alive_fn(pid)
            {
                entry.state = SessionState::Idle;
                entry.attention_reason = None;
            }
        }
    }

    let age_ms = now_ms.saturating_sub(entry.updated_at).max(0);
    match entry.state {
        SessionState::Working => {
            let ttl = if cross_boundary {
                MARKER_CROSS_BOUNDARY_WORKING_TTL_MS
            } else {
                MARKER_NATIVE_WORKING_TTL_MS
            };
            if age_ms > ttl {
                entry.state = SessionState::Idle;
                entry.attention_reason = None;
            }
        }
        SessionState::Confirm => {
            if age_ms > MARKER_CONFIRM_TTL_MS {
                entry.state = SessionState::Idle;
                entry.attention_reason = None;
            }
        }
        SessionState::Done => {
            if age_ms > MARKER_DONE_TTL_MS {
                entry.state = SessionState::Idle;
                entry.attention_reason = None;
            }
        }
        SessionState::Idle => {
            entry.attention_reason = None;
        }
    }

    enforce_inferred_semantics(
        &mut entry.state,
        entry.confidence,
        &mut entry.attention_reason,
    );

    !(entry.state == SessionState::Idle && age_ms > SESSION_IDLE_DROP_TTL_MS)
}

/// 使用系统原生进程探测校准单条标记。
pub fn reconcile_marker(
    entry: &mut MarkerEntry,
    cross_boundary: bool,
    now_ms: TimestampMs,
) -> bool {
    reconcile_marker_with_probe(entry, cross_boundary, now_ms, is_pid_alive)
}

#[cfg(test)]
mod tests {
    use core_types::session::{MarkerEntry, SessionState, StateConfidence};

    use super::{
        enforce_inferred_semantics, match_process_agent, reconcile_marker_with_probe,
        MARKER_CROSS_BOUNDARY_WORKING_TTL_MS, MARKER_DONE_TTL_MS,
    };

    #[test]
    fn match_process_agent_respects_strict_precedence() {
        // antigravity 必须先于 gemini（Orca 以 `agy.exe acp --gemini-dir ...` 启动）
        assert_eq!(
            match_process_agent("agy.exe", "agy.exe acp --gemini-dir /home/u/.gemini"),
            Some("antigravity")
        );
        // omp 必须先于 pi
        assert_eq!(
            match_process_agent("node", "/usr/local/bin/omp --session-dir /tmp/pi"),
            Some("omp")
        );
        // omo 必须先于 opencode
        assert_eq!(
            match_process_agent("node", "oh-my-opencode run --opencode"),
            Some("omo")
        );
        assert_eq!(
            match_process_agent("node", "@mariozechner/pi-coding-agent"),
            Some("pi")
        );
    }

    #[test]
    fn liveness_decay_and_lock6_inferred_invariant() {
        let now_ms = 1_765_700_000_000_i64;
        let mut native_working = MarkerEntry {
            agent: String::from("claude"),
            session_id: String::from("s1"),
            parent_session_id: None,
            state: SessionState::Working,
            confidence: StateConfidence::Exact,
            attention_reason: None,
            display_name: None,
            message: None,
            last_assistant_message: None,
            cwd: None,
            pid: Some(4242),
            source: None,
            updated_at: now_ms - 1_000,
            pending_approvals: 0,
            stop_fully_idle: false,
            waiting_background: false,
        };
        assert!(reconcile_marker_with_probe(
            &mut native_working,
            false,
            now_ms,
            |_| false
        ));
        assert_eq!(native_working.state, SessionState::Idle);

        // done 态即使进程退出也保留 10 分钟。
        let mut native_done = MarkerEntry {
            state: SessionState::Done,
            updated_at: now_ms - 60_000,
            ..native_working.clone()
        };
        assert!(reconcile_marker_with_probe(
            &mut native_done,
            false,
            now_ms,
            |_| false
        ));
        assert_eq!(native_done.state, SessionState::Done);
        native_done.updated_at = now_ms - MARKER_DONE_TTL_MS - 1_000;
        assert!(reconcile_marker_with_probe(
            &mut native_done,
            false,
            now_ms,
            |_| true
        ));
        assert_eq!(native_done.state, SessionState::Idle);

        // WSL 跨边界不检查宿主 PID，按 10 分钟衰减。
        let mut wsl_working = MarkerEntry {
            state: SessionState::Working,
            updated_at: now_ms - 5 * 60 * 1_000,
            ..native_working.clone()
        };
        assert!(reconcile_marker_with_probe(
            &mut wsl_working,
            true,
            now_ms,
            |_| false
        ));
        assert_eq!(wsl_working.state, SessionState::Working);
        wsl_working.updated_at = now_ms - MARKER_CROSS_BOUNDARY_WORKING_TTL_MS - 1_000;
        assert!(reconcile_marker_with_probe(
            &mut wsl_working,
            true,
            now_ms,
            |_| true
        ));
        assert_eq!(wsl_working.state, SessionState::Idle);

        // Lock #6: inferred 渠道绝不输出 done/confirm。
        let mut st = SessionState::Confirm;
        let mut reason = Some(String::from("等待审批"));
        enforce_inferred_semantics(&mut st, StateConfidence::Inferred, &mut reason);
        assert_eq!(st, SessionState::Idle);
        assert!(reason.is_none());
    }
}
