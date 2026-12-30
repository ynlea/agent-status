//! 存储核心基础设施测试：WAL 磁盘权限与读写并发、HKDF/AES-GCM 与 AAD 域隔离、设备心跳/标题/重命名/快照裁剪/巡检、一次性配对令牌。

use std::sync::Arc;

use core_types::common::now_timestamp_ms;
use core_types::session::{HistoryQuery, ReportRequest, Session, SessionState, StateConfidence};
use core_types::usage::{UsageEvent, UsageQuery, UsageReportRequest};
use hmac::{Hmac, Mac};
use sha2::Sha256;
use store::crypto::{
    decrypt_secret, derive_master_key, encrypt_secret, mask_secret, mcp_entry_token_aad,
    mcp_secret_aad, skill_source_token_aad,
};
use store::{DeviceStore, McpStore, SessionStore, SqliteStore, StoreError, UsageStore};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn make_session(
    machine_id: &str,
    agent: &str,
    session_id: &str,
    state: SessionState,
    updated_at_ms: i64,
) -> Session {
    Session {
        machine_id: machine_id.to_owned(),
        machine_name: None,
        agent: agent.to_owned(),
        session_id: session_id.to_owned(),
        display_name: session_id.to_owned(),
        state,
        confidence: StateConfidence::Exact,
        attention_reason: None,
        message: Some(String::from("实现核心存储引擎")),
        cwd: Some(String::from("/work/agent-status")),
        last_assistant_message: None,
        parent_session_id: None,
        source: Some(String::from("jsonl")),
        updated_at_ms,
        started_at_ms: None,
        real_usage: 0,
    }
}

#[test]
fn wal_disk_permissions_and_concurrent_read_write() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_dir = dir.path().join("data-store");
    let db_path = db_dir.join("qingya.db");

    let store = Arc::new(SqliteStore::open_with_readers(&db_path, 4)?);
    assert_eq!(store.db_dir(), Some(db_dir.as_path()));

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let dir_mode = std::fs::metadata(&db_dir)?.permissions().mode() & 0o777;
        let file_mode = std::fs::metadata(&db_path)?.permissions().mode() & 0o777;
        assert_eq!(dir_mode, 0o700, "数据目录应设为 0700");
        assert_eq!(file_mode, 0o600, "数据库文件应设为 0600");
    }

    let base_ms = 1_770_000_000_000_i64;
    // 预写入基线数据，随后并发执行 1 写线程 + 4 读线程验证 WAL 模式无锁冲突
    store.apply_report_detailed(&ReportRequest {
        machine_id: String::from("m-wal"),
        machine_name: String::from("WAL Host"),
        platform: String::from("linux"),
        arch: Some(String::from("amd64")),
        version: Some(String::from("v2.0.0")),
        binary_sha256: None,
        reported_at_ms: base_ms,
        full_snapshot: true,
        sessions: vec![make_session(
            "m-wal",
            "claude",
            "s-init",
            SessionState::Working,
            base_ms,
        )],
        mcp_gateway: None,
    })?;

    std::thread::scope(|scope| -> TestResult {
        let writer = Arc::clone(&store);
        let w_handle = scope.spawn(move || -> Result<(), StoreError> {
            for i in 1_i64..=15 {
                let ts = base_ms + i * 2_000;
                writer.apply_report_detailed(&ReportRequest {
                    machine_id: String::from("m-wal"),
                    machine_name: String::from("WAL Host"),
                    platform: String::from("linux"),
                    arch: Some(String::from("amd64")),
                    version: Some(String::from("v2.0.0")),
                    binary_sha256: None,
                    reported_at_ms: ts,
                    full_snapshot: false,
                    sessions: vec![make_session(
                        "m-wal",
                        "claude",
                        &format!("s-{i}"),
                        SessionState::Working,
                        ts,
                    )],
                    mcp_gateway: None,
                })?;
                writer.apply_usage_report(&UsageReportRequest {
                    machine_id: String::from("m-wal"),
                    machine_name: String::from("WAL Host"),
                    platform: String::from("linux"),
                    reported_at_ms: ts,
                    events: vec![UsageEvent {
                        dedupe_key: format!("wal-ev-{i}"),
                        machine_id: Some(String::from("m-wal")),
                        agent: String::from("claude"),
                        account_key: None,
                        model: Some(String::from("claude-sonnet-4-6")),
                        response_model: None,
                        thinking_level: None,
                        session_id: Some(format!("s-{i}")),
                        parent_session_id: None,
                        session_title: Some(format!("并发会话 {i}")),
                        cwd: Some(String::from("/work/agent-status")),
                        occurred_at_ms: ts,
                        input_tokens: 1_000,
                        output_tokens: 200,
                        reasoning_tokens: 0,
                        cache_write_tokens: 0,
                        cache_write_1h_tokens: 0,
                        cache_read_tokens: 500,
                        reported_cost_usd: None,
                        duration_ms: 1_200,
                        ttft_ms: 200,
                        streaming_ms: 1_000,
                        is_turn_start: true,
                    }],
                    timing_patches: Vec::new(),
                    context_snapshots: Vec::new(),
                })?;
            }
            Ok(())
        });

        let mut readers = Vec::with_capacity(4);
        for _ in 0..4 {
            let reader = Arc::clone(&store);
            readers.push(scope.spawn(move || -> Result<(), StoreError> {
                for _ in 0..20 {
                    let machines = reader.list_machines()?;
                    assert!(!machines.is_empty());
                    let _sessions = reader.list_sessions("m-wal")?;
                    let _summary = reader.usage_summary(&UsageQuery {
                        machine_id: Some(String::from("m-wal")),
                        ..UsageQuery::default()
                    })?;
                }
                Ok(())
            }));
        }

        w_handle.join().map_err(|_| "writer thread panicked")??;
        for r in readers {
            r.join().map_err(|_| "reader thread panicked")??;
        }
        Ok(())
    })?;

    let summary = store.usage_summary(&UsageQuery {
        machine_id: Some(String::from("m-wal")),
        ..UsageQuery::default()
    })?;
    assert_eq!(summary.metrics.event_count, 15);
    assert_eq!(summary.metrics.real_usage, 15 * 1_700);
    Ok(())
}

#[test]
fn hkdf_rfc5869_parity_aes_gcm_and_aad_domain_separation() -> TestResult {
    // 使用原生 HMAC-SHA256 手算 RFC 5869 Extract + Expand，与 Go internal/store/mcp_crypto.go 保持字节级一致
    type HmacSha256 = Hmac<Sha256>;
    let raw_key = "super-secret-master-passphrase-2026";
    let salt = b"agent-status:mcp-secrets:v1";
    let info = b"aes-256-gcm-master-key";

    let mut mac_extract = HmacSha256::new_from_slice(salt)?;
    mac_extract.update(raw_key.as_bytes());
    let prk = mac_extract.finalize().into_bytes();

    let mut mac_expand = HmacSha256::new_from_slice(&prk)?;
    mac_expand.update(info);
    mac_expand.update(&[0x01]);
    let expected_okm = mac_expand.finalize().into_bytes();

    let derived = derive_master_key(raw_key)?;
    assert_eq!(derived.as_slice(), expected_okm.as_slice());

    // 空白密钥应返回 SecretKeyMissing
    assert!(matches!(
        derive_master_key("   "),
        Err(StoreError::SecretKeyMissing)
    ));

    // AES-256-GCM 往返 + 随机 Nonce + AAD 跨表/跨作用域严格隔离
    let aad_global = mcp_secret_aad("global", "OPENAI_API_KEY");
    let aad_machine = mcp_secret_aad("machine:m1", "OPENAI_API_KEY");
    let aad_other_name = mcp_secret_aad("global", "OTHER_KEY");
    let aad_entry = mcp_entry_token_aad("tok_123");
    let aad_skill = skill_source_token_aad("src_123");

    let (nonce1, ct1) = encrypt_secret(&derived, &aad_global, "sk-live-secret-9999")?;
    let (nonce2, ct2) = encrypt_secret(&derived, &aad_global, "sk-live-secret-9999")?;
    assert_ne!(nonce1, nonce2, "每次加密必须使用独立 CSPRNG nonce");
    assert_ne!(ct1, ct2);

    let plain = decrypt_secret(&derived, &aad_global, &nonce1, &ct1)?;
    assert_eq!(plain, "sk-live-secret-9999");

    // 任一不同 AAD 都必须解密失败
    assert!(decrypt_secret(&derived, &aad_machine, &nonce1, &ct1).is_err());
    assert!(decrypt_secret(&derived, &aad_other_name, &nonce1, &ct1).is_err());
    assert!(decrypt_secret(&derived, &aad_entry, &nonce1, &ct1).is_err());
    assert!(decrypt_secret(&derived, &aad_skill, &nonce1, &ct1).is_err());

    // 篡改密文必须解密失败
    let mut tampered = ct1.clone();
    tampered.push('A');
    assert!(decrypt_secret(&derived, &aad_global, &nonce1, &tampered).is_err());

    // 脱敏边界测试（与 Go MaskSecret 保持字节级一致）
    assert_eq!(mask_secret(""), "····");
    assert_eq!(mask_secret("abcd"), "····");
    assert_eq!(mask_secret("123456"), "···56");
    assert_eq!(mask_secret("sk-global-1234567890abcd"), "sk-···abcd");
    assert_eq!(mask_secret("中文密钥测试值九十十一二"), "中文···十十一二");
    Ok(())
}

#[test]
fn devices_heartbeat_name_locked_working_streak_full_snapshot_and_cleanup() -> TestResult {
    let store = SqliteStore::open_in_memory()?.with_secret_key("device-test-master-key")?;
    let t0 = 1_770_100_000_000_i64;

    // 1. 首次心跳：was_online=false；初始 idle 不记 history，working 记 history 且记录 started_at_ms
    let mut s_work = make_session("m1", "claude", "sess-1", SessionState::Working, t0);
    s_work.message = Some(String::from("重构 SQLite 存储层"));
    let s_idle = make_session("m1", "codex", "sess-idle", SessionState::Idle, t0);

    let out1 = store.apply_report_detailed(&ReportRequest {
        machine_id: String::from("m1"),
        machine_name: String::from("Original Host"),
        platform: String::from("linux"),
        arch: Some(String::from("arm64")),
        version: Some(String::from("v2.1.0")),
        binary_sha256: Some(String::from("deadbeef")),
        reported_at_ms: t0,
        full_snapshot: true,
        sessions: vec![s_work.clone(), s_idle],
        mcp_gateway: None,
    })?;
    assert!(!out1.was_online);
    assert_eq!(out1.changed.len(), 2);
    let hist1 = store.list_history(&HistoryQuery {
        machine_id: Some(String::from("m1")),
        ..HistoryQuery::default()
    })?;
    assert_eq!(hist1.items.len(), 1, "首次上报 idle 会话不应写入 history");
    assert_eq!(
        hist1.items.first().map(|h| h.to_state),
        Some(SessionState::Working)
    );

    // 2. 连续 working 保留原始 started_at_ms
    let t1 = t0 + 30_000;
    s_work.updated_at_ms = t1;
    let out2 = store.apply_report_detailed(&ReportRequest {
        machine_id: String::from("m1"),
        machine_name: String::from("Original Host"),
        platform: String::from("linux"),
        arch: None,
        version: None,
        binary_sha256: None,
        reported_at_ms: t1,
        full_snapshot: false,
        sessions: vec![s_work.clone()],
        mcp_gateway: None,
    })?;
    assert!(out2.was_online);
    assert!(out2.changed.is_empty(), "同状态心跳不应重复计入 changed");
    let sessions_now = store.list_sessions("m1")?;
    let s1_row = sessions_now
        .iter()
        .find(|s| s.session_id == "sess-1")
        .ok_or("sess-1 missing")?;
    assert_eq!(s1_row.started_at_ms, Some(t0));

    // 3. working -> done 计算 duration_sec 并清空 started_at_ms，同时从 last_assistant_message 提取纯文本 detail
    let t2 = t0 + 125_000;
    let mut s_done = s_work.clone();
    s_done.state = SessionState::Done;
    s_done.updated_at_ms = t2;
    s_done.last_assistant_message = Some(String::from(
        "```rust\ncode();\n```\n\n## **已通过全部测试**",
    ));
    let out3 = store.apply_report_detailed(&ReportRequest {
        machine_id: String::from("m1"),
        machine_name: String::from("Original Host"),
        platform: String::from("linux"),
        arch: None,
        version: None,
        binary_sha256: None,
        reported_at_ms: t2,
        full_snapshot: false,
        sessions: vec![s_done],
        mcp_gateway: None,
    })?;
    assert_eq!(out3.changed.len(), 1);
    assert_eq!(out3.changed.first().and_then(|s| s.started_at_ms), None);

    let hist2 = store.list_history(&HistoryQuery {
        machine_id: Some(String::from("m1")),
        ..HistoryQuery::default()
    })?;
    assert_eq!(hist2.items.len(), 2);
    let newest = hist2.items.first().ok_or("missing newest history")?;
    assert_eq!(newest.from_state, Some(SessionState::Working));
    assert_eq!(newest.to_state, SessionState::Done);
    assert_eq!(newest.duration_sec, 125);
    assert_eq!(newest.detail.as_deref(), Some("已通过全部测试"));

    // 4. rename_machine 锁定 name_locked，后续心跳与用量上报都不得覆盖机器名
    let renamed = store.rename_machine("m1", "Studio Mac")?;
    assert!(renamed.name_locked);
    assert_eq!(renamed.machine_name, "Studio Mac");

    let t3 = t2 + 10_000;
    let mut s_confirm = make_session("m1", "claude", "sess-confirm", SessionState::Confirm, t3);
    s_confirm.attention_reason = Some(String::from("需要授权执行命令"));
    let out4 = store.apply_report_detailed(&ReportRequest {
        machine_id: String::from("m1"),
        machine_name: String::from("Overwritten Attempt"),
        platform: String::from("linux"),
        arch: None,
        version: None,
        binary_sha256: None,
        reported_at_ms: t3,
        full_snapshot: true,
        sessions: vec![s_confirm],
        mcp_gateway: None,
    })?;
    // full_snapshot 移除了 sess-1 (done) 和 sess-idle (idle)
    assert_eq!(out4.removed_sessions.len(), 2);
    let m1 = store.get_machine("m1")?.ok_or("m1 missing")?;
    assert_eq!(m1.machine_name, "Studio Mac");
    assert!(m1.name_locked);

    // 5. list_history 游标分页 + 非法游标校验
    let page1 = store.list_history(&HistoryQuery {
        machine_id: Some(String::from("m1")),
        limit: Some(2),
        ..HistoryQuery::default()
    })?;
    assert_eq!(page1.items.len(), 2);
    assert!(page1.has_more);
    let cursor = page1.next_cursor.ok_or("expected next_cursor")?;
    let page2 = store.list_history(&HistoryQuery {
        machine_id: Some(String::from("m1")),
        limit: Some(2),
        cursor: Some(cursor),
        ..HistoryQuery::default()
    })?;
    assert_eq!(page2.items.len(), 2);
    assert!(!page2.has_more);
    assert!(matches!(
        store.list_history(&HistoryQuery {
            cursor: Some(String::from("!!!not-base64!!!")),
            ..HistoryQuery::default()
        }),
        Err(StoreError::InvalidInput(_))
    ));

    // 6. cleanup_stale：下线超时机器，将 working/confirm 重置为 idle，同时保留 done 状态
    let mut s_keep_done = make_session("m1", "codex", "sess-done-keep", SessionState::Done, t3);
    s_keep_done.message = Some(String::from("已完成任务"));
    store.apply_report_detailed(&ReportRequest {
        machine_id: String::from("m1"),
        machine_name: String::from("Ignored"),
        platform: String::from("linux"),
        arch: None,
        version: None,
        binary_sha256: None,
        reported_at_ms: t3,
        full_snapshot: false,
        sessions: vec![s_keep_done],
        mcp_gateway: None,
    })?;

    // t3 已远早于当前真实时间，所以用很短的 offline_after_ms=1000 立即触发离线清理
    let cleanup = store.cleanup_stale(1, 1000, 1, t3 + 5_000)?;
    assert_eq!(cleanup.offline_machines.len(), 1);
    assert_eq!(cleanup.reset_sessions.len(), 1);
    assert_eq!(
        cleanup
            .reset_sessions
            .first()
            .map(|s| s.session_id.as_str()),
        Some("sess-confirm")
    );
    let m1_after = store.get_machine("m1")?.ok_or("m1 missing after cleanup")?;
    assert!(!m1_after.online);
    let sessions_after = store.list_sessions("m1")?;
    let kept_done = sessions_after
        .iter()
        .find(|s| s.session_id == "sess-done-keep")
        .ok_or("done session should remain")?;
    assert_eq!(kept_done.state, SessionState::Done);

    // 7. delete_machine 级联清理，包括 machine:<id> 密钥
    store.upsert_mcp_secret("machine:m1", "LOCAL_TOK", Some("desc"), "secret-val")?;
    assert_eq!(store.list_mcp_secrets(Some("machine:m1"))?.len(), 1);
    store.delete_machine("m1")?;
    assert!(store.get_machine("m1")?.is_none());
    assert!(store.list_sessions("m1")?.is_empty());
    assert!(store.list_mcp_secrets(Some("machine:m1"))?.is_empty());
    assert!(matches!(
        store.delete_machine("m1"),
        Err(StoreError::MachineNotFound(_))
    ));
    Ok(())
}

#[test]
fn pairing_tokens_single_use_and_exchange() -> TestResult {
    let store = SqliteStore::open_in_memory()?;
    let now = now_timestamp_ms();

    // create + atomic single-use consume
    let (tok1, exp1) = store.create_pairing_token(120, Some("Mac Studio"))?;
    assert!(tok1.starts_with("pt_"));
    assert!(exp1 > now);
    assert!(store.consume_pairing_token(&tok1, "m-pair-1")?);
    assert!(
        !store.consume_pairing_token(&tok1, "m-pair-2")?,
        "一次性配对令牌严禁重复消费"
    );
    assert!(!store.consume_pairing_token("pt_nonexistent", "m-pair-3")?);

    // exchange_pairing_token 原子建机并拒绝重放
    let (tok2, _) = store.create_pairing_token(0, None)?;
    let exchanged = store.exchange_pairing_token(
        &tok2,
        Some("m-exchanged"),
        Some("Dev Laptop"),
        Some("darwin"),
        Some("arm64"),
    )?;
    assert_eq!(
        exchanged,
        Some((String::from("m-exchanged"), String::from("Dev Laptop")))
    );
    let machine = store
        .get_machine("m-exchanged")?
        .ok_or("exchanged machine should exist")?;
    assert_eq!(machine.machine_name, "Dev Laptop");
    assert_eq!(machine.platform, "darwin");
    assert_eq!(machine.arch.as_deref(), Some("arm64"));

    // 重放同一个 token 必须返回 None
    assert!(store
        .exchange_pairing_token(&tok2, Some("m-other"), None, None, None)?
        .is_none());
    Ok(())
}

#[test]
fn qingya_store_blanket_impl_and_rename_machine_fts_sync() -> TestResult {
    fn assert_qingya_store<T: store::QingyaStore>() {}
    assert_qingya_store::<SqliteStore>();

    let store = SqliteStore::open_in_memory()?;
    let t0 = 1_770_600_000_000_i64;
    let (changed, was_online) = store.apply_report(&ReportRequest {
        machine_id: String::from("m-ren"),
        machine_name: String::from("OldHostname"),
        platform: String::from("linux"),
        arch: None,
        version: None,
        binary_sha256: None,
        reported_at_ms: t0,
        full_snapshot: true,
        sessions: vec![make_session(
            "m-ren",
            "claude",
            "s-ren",
            SessionState::Working,
            t0,
        )],
        mcp_gateway: None,
    })?;
    assert!(!was_online);
    assert_eq!(changed.len(), 1);
    assert_eq!(store.list_history_entries(10)?.len(), 1);

    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-ren"),
        machine_name: String::from("OldHostname"),
        platform: String::from("linux"),
        reported_at_ms: t0,
        events: vec![UsageEvent {
            dedupe_key: String::from("ren-ev-1"),
            machine_id: None,
            agent: String::from("claude"),
            account_key: None,
            model: Some(String::from("claude-sonnet-4-6")),
            response_model: None,
            thinking_level: None,
            session_id: Some(String::from("s-ren")),
            parent_session_id: None,
            session_title: Some(String::from("迁移任务")),
            cwd: Some(String::from("/work/repo")),
            occurred_at_ms: t0,
            input_tokens: 1_000,
            output_tokens: 200,
            reasoning_tokens: 0,
            cache_write_tokens: 0,
            cache_write_1h_tokens: 0,
            cache_read_tokens: 0,
            reported_cost_usd: None,
            duration_ms: 1_000,
            ttft_ms: 200,
            streaming_ms: 800,
            is_turn_start: true,
        }],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;

    // 重命名后，session_rollups.search_text 与 FTS5 索引必须同步命中新机器名
    store.rename_machine("m-ren", "AlphaWorkstation")?;
    let hits = store.list_session_history(&core_types::session::SessionHistoryQuery {
        query: Some(String::from("AlphaWorkstation")),
        rollup_subagents: true,
        ..Default::default()
    })?;
    assert_eq!(hits.total, 1);
    assert_eq!(
        hits.items.first().map(|s| s.machine_name.as_str()),
        Some("AlphaWorkstation")
    );
    Ok(())
}

#[test]
fn session_sync_baseline_delta_idempotency_and_resync() -> TestResult {
    use core_types::session::{SessionKey, SessionSyncMode, SessionSyncRequest};

    let store = SqliteStore::open_in_memory()?;
    let t0 = 1_770_000_000_000_i64;
    let first = SessionSyncRequest {
        sync_protocol_version: 1,
        mode: SessionSyncMode::Baseline,
        machine_id: String::from("m-sync"),
        machine_name: String::from("Sync Host"),
        platform: String::from("linux"),
        arch: Some(String::from("x86_64")),
        version: Some(String::from("v2")),
        binary_sha256: None,
        generation: String::from("gen-a"),
        sequence: 1,
        reported_at_ms: t0,
        sessions: vec![make_session(
            "m-sync",
            "codex",
            "s-1",
            SessionState::Working,
            t0,
        )],
        removed: Vec::new(),
        mcp_gateway: None,
    };

    let accepted = store.apply_session_sync(&first)?;
    assert_eq!(accepted.response.as_ref().map(|r| r.accepted_sequence), Some(1));
    assert!(!accepted.response.as_ref().is_some_and(|r| r.resync_required));
    assert_eq!(store.list_sessions("m-sync")?.len(), 1);

    let repeated = store.apply_session_sync(&first)?;
    assert_eq!(repeated.response.as_ref().map(|r| r.accepted_sequence), Some(1));
    assert!(repeated.changed.is_empty());

    let mut delta = first.clone();
    delta.mode = SessionSyncMode::Delta;
    delta.sequence = 2;
    delta.sessions = Vec::new();
    delta.removed = vec![SessionKey {
        agent: String::from("codex"),
        session_id: String::from("s-1"),
    }];
    let delta_outcome = store.apply_session_sync(&delta)?;
    assert_eq!(delta_outcome.response.as_ref().map(|r| r.accepted_sequence), Some(2));
    assert_eq!(store.list_sessions("m-sync")?.len(), 0);

    let mut jumped = delta.clone();
    jumped.sequence = 4;
    let jumped_outcome = store.apply_session_sync(&jumped)?;
    assert!(jumped_outcome.response.as_ref().is_some_and(|r| r.resync_required));

    let mut changed_same_sequence = delta.clone();
    changed_same_sequence.removed.clear();
    changed_same_sequence.sessions = vec![make_session(
        "m-sync",
        "codex",
        "s-2",
        SessionState::Done,
        t0 + 1_000,
    )];
    let changed_outcome = store.apply_session_sync(&changed_same_sequence)?;
    assert!(changed_outcome.response.as_ref().is_some_and(|r| r.resync_required));

    let mut new_generation = first.clone();
    new_generation.generation = String::from("gen-b");
    let new_outcome = store.apply_session_sync(&new_generation)?;
    assert_eq!(new_outcome.response.as_ref().map(|r| r.accepted_sequence), Some(1));
    assert!(!new_outcome.response.as_ref().is_some_and(|r| r.resync_required));

    let heartbeat = store.apply_monitor_heartbeat(&core_types::session::MonitorHeartbeatRequest {
        sync_protocol_version: 1,
        machine_id: String::from("m-sync"),
        machine_name: String::from("Sync Host"),
        platform: String::from("linux"),
        arch: None,
        version: None,
        binary_sha256: None,
        generation: String::from("gen-b"),
        last_sequence: 1,
        session_count: 1,
        reported_at_ms: t0 + 2_000,
    })?;
    assert!(!heartbeat.resync_required);
    assert_eq!(heartbeat.accepted_sequence, 1);
    Ok(())
}
