use core_types::mcp::McpLinkConfidence;
use core_types::session::SessionState;
use mcp_gateway::redact::{
    redact_config_text, redact_error_text, Redactor, MASK_PAYLOAD, MASK_REDACTED,
    MAX_CALL_PAYLOAD_BYTES, MAX_ERROR_BYTES,
};
use mcp_gateway::server::{is_allowed_loopback_origin, is_loopback_host_header};
use mcp_gateway::session_linker::{
    extract_paths_from_tool_args, match_agent_session, AgentSessionCandidate, SessionLinkRequest,
};
use mcp_gateway::tokens::{
    compile_entry_tokens, generate_entry_token, load_or_create_fallback_token, match_entry_token,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn three_stage_vault_redactor_scrubs_keys_patterns_and_vault_values() -> TestResult {
    let vault_long = String::from("SuperSecretVaultToken2026Long");
    let vault_short = String::from("SuperSecret");
    let redactor = Redactor::new(vec![vault_short, vault_long.clone()]);

    // Stage 1: 结构化 JSON 键脱敏，同时豁免 token 指标字段
    let payload = serde_json::json!({
        "api_key": "raw-api-key-val",
        "accessToken": "tok-12345",
        "Authorization": "Bearer real-jwt-token",
        "cookie": "sid=abc",
        "tokens": 1200,
        "progress_token": "prog-42",
        "input_tokens": 500,
        "nested": {
            "note": format!("leak: {vault_long} and https://alice:pass123@db.local/app?token=zzz&ok=1 and sk-1234567890abcdef and qy_ent_0123456789abcdef")
        }
    });
    let (stored_json, orig_bytes, truncated) = redactor.prepare_payload_for_storage(&payload);
    assert!(!truncated);
    assert!(orig_bytes > 0);
    let parsed: serde_json::Value = serde_json::from_str(&stored_json)?;
    assert_eq!(
        parsed.get("api_key").and_then(serde_json::Value::as_str),
        Some(MASK_PAYLOAD)
    );
    assert_eq!(
        parsed.get("accessToken").and_then(serde_json::Value::as_str),
        Some(MASK_PAYLOAD)
    );
    assert_eq!(
        parsed.get("tokens").and_then(serde_json::Value::as_i64),
        Some(1200)
    );
    assert_eq!(
        parsed
            .get("progress_token")
            .and_then(serde_json::Value::as_str),
        Some("prog-42")
    );
    let note = parsed
        .get("nested")
        .and_then(|n| n.get("note"))
        .and_then(serde_json::Value::as_str)
        .unwrap_or("");
    assert!(!note.contains("SuperSecretVaultToken2026Long"));
    assert!(!note.contains("VaultToken2026Long"));
    assert!(!note.contains("pass123"));
    assert!(!note.contains("zzz"));
    assert!(!note.contains("sk-1234567890abcdef"));
    assert!(!note.contains("qy_ent_0123456789abcdef"));
    assert!(note.contains(MASK_REDACTED));

    // Stage 2: CLI 与配置文本脱敏（配置文本保留 ${secret:...} 占位符）
    let err_line = redact_error_text("cmd -p mySecret99 --token abcdefgh Authorization: Bearer tok999");
    assert!(!err_line.contains("mySecret99"));
    assert!(!err_line.contains("abcdefgh"));
    assert!(!err_line.contains("tok999"));

    let cfg_line = redact_config_text("Authorization: Bearer ${secret:API_KEY}");
    assert!(cfg_line.contains("${secret:API_KEY}"));

    // 长度上限（UTF-8 边界安全）
    let huge_err = format!("错误前缀：{}", "中".repeat(600));
    let cut_err = redactor.truncate_error_1kb(&huge_err);
    assert!(cut_err.len() <= MAX_ERROR_BYTES);
    assert!(std::str::from_utf8(cut_err.as_bytes()).is_ok());

    let huge_payload = serde_json::json!({ "blob": "a".repeat(80 * 1024) });
    let (cut_json, _, is_trunc) = redactor.prepare_payload_for_storage(&huge_payload);
    assert!(is_trunc);
    assert!(cut_json.len() <= MAX_CALL_PAYLOAD_BYTES);

    Ok(())
}

#[test]
fn host_and_origin_dns_rebinding_guards() {
    // Host 白名单
    assert!(is_loopback_host_header("127.0.0.1:18790"));
    assert!(is_loopback_host_header("127.0.0.1"));
    assert!(is_loopback_host_header("localhost:18790"));
    assert!(is_loopback_host_header("[::1]:18790"));
    assert!(!is_loopback_host_header(""));
    assert!(!is_loopback_host_header("evil.com:18790"));
    assert!(!is_loopback_host_header("127.0.0.1.evil.com"));
    assert!(!is_loopback_host_header("0.0.0.0:18790"));

    // Origin 白名单（放行 tauri.localhost，严禁 "null"）
    assert!(is_allowed_loopback_origin("http://localhost:3000"));
    assert!(is_allowed_loopback_origin("http://127.0.0.1:18790"));
    assert!(is_allowed_loopback_origin("http://[::1]:18790"));
    assert!(is_allowed_loopback_origin("https://tauri.localhost"));
    assert!(is_allowed_loopback_origin("http://tauri.localhost"));
    assert!(!is_allowed_loopback_origin("null"));
    assert!(!is_allowed_loopback_origin("NULL"));
    assert!(!is_allowed_loopback_origin("https://evil.com"));
    assert!(!is_allowed_loopback_origin("http://localhost.evil.com"));
    assert!(!is_allowed_loopback_origin("file:///etc/passwd"));
}

#[test]
fn entry_token_generation_matching_and_fallback_persistence() -> TestResult {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("local_entry_token");
    let created = load_or_create_fallback_token(Some(&path))?;
    let raw = created.token.clone().ok_or("missing raw token")?;
    assert!(raw.starts_with("qy_ent_"));
    assert_eq!(raw.len(), 7 + 32);

    let reloaded = load_or_create_fallback_token(Some(&path))?;
    assert_eq!(reloaded.token, created.token);

    let compiled = compile_entry_tokens(&[created]);
    assert!(match_entry_token(&compiled, &raw).is_some());
    assert!(match_entry_token(&compiled, &generate_entry_token()).is_none());
    assert!(match_entry_token(&compiled, "").is_none());
    Ok(())
}

#[test]
fn five_tier_peer_pid_session_linker_is_conservative() -> TestResult {
    let candidates = vec![
        AgentSessionCandidate {
            session_id: String::from("sess-a"),
            agent: String::from("claude"),
            display_name: String::from("Repo A"),
            state: SessionState::Working,
            cwd: String::from("/work/repo-a"),
            parent_session_id: String::new(),
            owner_pid: 4001,
            updated_at_ms: 1000,
            started_at_ms: Some(900),
        },
        AgentSessionCandidate {
            session_id: String::from("sess-a-sub"),
            agent: String::from("claude"),
            display_name: String::from("Subagent"),
            state: SessionState::Working,
            cwd: String::from("/work/repo-a"),
            parent_session_id: String::from("sess-a"),
            owner_pid: 4001,
            updated_at_ms: 1000,
            started_at_ms: Some(950),
        },
        AgentSessionCandidate {
            session_id: String::from("sess-b"),
            agent: String::from("claude"),
            display_name: String::from("Repo B"),
            state: SessionState::Done,
            cwd: String::from("/work/repo-b"),
            parent_session_id: String::new(),
            owner_pid: 5002,
            updated_at_ms: 1000,
            started_at_ms: None,
        },
    ];

    // Tier 0: 显式 ID
    let t0 = match_agent_session(
        &SessionLinkRequest {
            explicit_session_id: String::from("sess-b"),
            ..SessionLinkRequest::default()
        },
        &candidates,
    );
    assert_eq!(t0.session_id, "sess-b");
    assert_eq!(t0.confidence, Some(McpLinkConfidence::Exact));

    // Tier 1: 祖先 PID 命中（且子代理被自动过滤，不触发歧义）
    let t1 = match_agent_session(
        &SessionLinkRequest {
            client_kind: String::from("claude-code"),
            peer_pid: 9999,
            peer_ancestors: vec![9999, 4001],
            ..SessionLinkRequest::default()
        },
        &candidates,
    );
    assert_eq!(t1.session_id, "sess-a");
    assert_eq!(t1.confidence, Some(McpLinkConfidence::Exact));
    assert_eq!(t1.reason, "pid");

    // 已知 PID 全不匹配时保守留空，不落入唯一 working 误绑
    let mismatch = match_agent_session(
        &SessionLinkRequest {
            client_kind: String::from("claude-code"),
            peer_pid: 7777,
            peer_ancestors: vec![7777],
            ..SessionLinkRequest::default()
        },
        &candidates,
    );
    assert!(!mismatch.is_linked());

    // Tier 2a: 工具参数路径命中
    let args_val = serde_json::json!({"file_path": "/work/repo-b/src/main.rs"});
    let args_map = args_val.as_object().ok_or("not obj")?;
    let paths = extract_paths_from_tool_args(args_map);
    let t2 = match_agent_session(
        &SessionLinkRequest {
            client_kind: String::from("claude-code"),
            tool_arg_paths: paths,
            ..SessionLinkRequest::default()
        },
        &candidates,
    );
    assert_eq!(t2.session_id, "sess-b");
    assert_eq!(t2.confidence, Some(McpLinkConfidence::Exact));

    // Tier 3: 无 PID 线索时唯一 working 会话推断命中
    let t3 = match_agent_session(
        &SessionLinkRequest {
            client_kind: String::from("claude-code"),
            ..SessionLinkRequest::default()
        },
        &candidates,
    );
    assert_eq!(t3.session_id, "sess-a");
    assert_eq!(t3.confidence, Some(McpLinkConfidence::Inferred));
    Ok(())
}
