//! 订阅额度快照与窗口归因、远程运维命令队列（SSRF 校验 / 串行租约 / 自更新互斥与上线确认 / 超时回收）测试。

use core_types::command::{
    CommandListQuery, CommandPayload, CommandProgressRequest, CommandResultRequest, CommandStage,
    CommandStatus, CommandType, EnqueueCommandRequest, COMMAND_APP_MONITOR,
};
use core_types::common::now_timestamp_ms;
use core_types::quota::{
    AgentQuotaSnapshot, QuotaBucket, QuotaDiagnostic, QuotaQuery, QuotaReportRequest, QuotaStatus,
    QuotaWindowKind, QuotaWindowUsageBucketSpec, QuotaWindowUsageRequest,
};
use core_types::usage::{UsageEvent, UsageReportRequest};
use store::commands::{
    validate_release_download_url, COMMAND_QUEUED_TIMEOUT_MS, SELF_UPDATE_AWAITING_ONLINE_MS,
};
use store::{CommandStore, QuotaStore, SqliteStore, StoreError, UsageStore};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn make_usage_ev(
    key: &str,
    agent: &str,
    account_key: Option<&str>,
    model: &str,
    at_ms: i64,
    input: i64,
    output: i64,
) -> UsageEvent {
    UsageEvent {
        dedupe_key: key.to_owned(),
        machine_id: None,
        agent: agent.to_owned(),
        account_key: account_key.map(str::to_owned),
        model: Some(model.to_owned()),
        response_model: None,
        thinking_level: None,
        session_id: Some(format!("s-{key}")),
        parent_session_id: None,
        session_title: None,
        cwd: Some(String::from("/work/proj")),
        occurred_at_ms: at_ms,
        input_tokens: input,
        output_tokens: output,
        reasoning_tokens: 0,
        cache_write_tokens: 0,
        cache_write_1h_tokens: 0,
        cache_read_tokens: 0,
        reported_cost_usd: None,
        duration_ms: 1_000,
        ttft_ms: 200,
        streaming_ms: 800,
        is_turn_start: true,
    }
}

#[test]
fn quotas_preserve_prior_buckets_cleanup_default_and_window_usage() -> TestResult {
    let store = SqliteStore::open_in_memory()?;
    let now_ms = 1_770_200_000_000_i64;

    let ok_bucket = QuotaBucket::from_remaining_pct(
        "five_hour",
        None,
        "5h Session",
        QuotaWindowKind::FiveHours,
        Some(300),
        72.5,
        Some(now_ms + 2 * 3_600_000),
    );

    // 1. 先上报 default 账号，再上报真实账号 -> 应自动清理陈旧 default 行
    let rep1 = store.apply_quota_report(&QuotaReportRequest {
        machine_id: String::from("m-q"),
        machine_name: String::from("Quota Box"),
        platform: String::from("linux"),
        reported_at_ms: now_ms,
        full_snapshot: false,
        snapshots: vec![AgentQuotaSnapshot {
            machine_id: String::from("m-q"),
            machine_name: None,
            machine_online: true,
            agent: String::from("claude"),
            account_key: String::from("default"),
            account_label: None,
            plan_tier: Some(String::from("Max")),
            source: String::from("oauth"),
            status: QuotaStatus::Ok,
            error_reason: None,
            buckets: vec![ok_bucket.clone()],
            captured_at_ms: now_ms,
            updated_at_ms: now_ms,
        }],
        diagnostics: vec![QuotaDiagnostic {
            agent: String::from("claude"),
            installed: true,
            logged_in: true,
            disabled: false,
            source: Some(String::from("oauth")),
            status: QuotaStatus::Ok,
            message: None,
        }],
    })?;
    assert_eq!(rep1, 1);

    // 2. 真实账号到达后，旧 default 行被清除；随后发生瞬时错误且空桶 -> 保留历史桶与 plan_tier
    store.apply_quota_report(&QuotaReportRequest {
        machine_id: String::from("m-q"),
        machine_name: String::from("Quota Box"),
        platform: String::from("linux"),
        reported_at_ms: now_ms + 5_000,
        full_snapshot: false,
        snapshots: vec![AgentQuotaSnapshot {
            machine_id: String::from("m-q"),
            machine_name: None,
            machine_online: true,
            agent: String::from("claude"),
            account_key: String::from("alice@example.com"),
            account_label: Some(String::from("Alice")),
            plan_tier: Some(String::from("Max 20x")),
            source: String::from("oauth"),
            status: QuotaStatus::Ok,
            error_reason: None,
            buckets: vec![ok_bucket],
            captured_at_ms: now_ms + 5_000,
            updated_at_ms: now_ms + 5_000,
        }],
        diagnostics: Vec::new(),
    })?;

    let list_after_real = store.list_quotas(&QuotaQuery {
        machine_id: Some(String::from("m-q")),
        agent: Some(String::from("claude")),
    })?;
    assert_eq!(list_after_real.quotas.len(), 1);
    assert_eq!(
        list_after_real.quotas.first().map(|q| q.account_key.as_str()),
        Some("alice@example.com")
    );

    // 瞬时 429 错误空桶上报
    store.apply_quota_report(&QuotaReportRequest {
        machine_id: String::from("m-q"),
        machine_name: String::from("Quota Box"),
        platform: String::from("linux"),
        reported_at_ms: now_ms + 60_000,
        full_snapshot: false,
        snapshots: vec![AgentQuotaSnapshot {
            machine_id: String::from("m-q"),
            machine_name: None,
            machine_online: true,
            agent: String::from("claude"),
            account_key: String::from("alice@example.com"),
            account_label: None,
            plan_tier: None,
            source: String::from("oauth"),
            status: QuotaStatus::RateLimited,
            error_reason: Some(String::from("HTTP 429")),
            buckets: Vec::new(),
            captured_at_ms: now_ms + 60_000,
            updated_at_ms: now_ms + 60_000,
        }],
        diagnostics: Vec::new(),
    })?;
    let list_degraded = store.list_quotas(&QuotaQuery {
        machine_id: Some(String::from("m-q")),
        agent: Some(String::from("claude")),
    })?;
    let snap = list_degraded.quotas.first().ok_or("snapshot missing")?;
    assert_eq!(snap.status, QuotaStatus::RateLimited);
    assert_eq!(snap.buckets.len(), 1, "瞬时错误空桶应保留上次成功抓取的桶");
    assert_eq!(snap.plan_tier.as_deref(), Some("Max 20x"));
    assert_eq!(snap.captured_at_ms, now_ms + 5_000);

    // 3. 写入多渠道模型用量，测试 quota_window_usage 按渠道模型池归因与多账号隔离
    let in_win = now_ms - 3_600_000; // 距 now_ms 1 小时前，落在 5h 窗口内
    let out_win = now_ms - 6 * 3_600_000; // 落在 5h 窗口外
    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-q"),
        machine_name: String::from("Quota Box"),
        platform: String::from("linux"),
        reported_at_ms: now_ms,
        events: vec![
            // claude: opus / sonnet / haiku + 窗口外一条
            make_usage_ev("c-opus", "claude", Some("alice@example.com"), "claude-opus-4-6", in_win, 10_000, 2_000),
            make_usage_ev("c-sonnet", "claude", Some("alice@example.com"), "claude-sonnet-4-6", in_win, 4_000, 1_000),
            make_usage_ev("c-haiku", "claude", Some("alice@example.com"), "claude-haiku-4-5", in_win, 2_000, 500),
            make_usage_ev("c-old", "claude", Some("alice@example.com"), "claude-opus-4-6", out_win, 99_000, 1_000),
            // claude 匿名旧事件（单账号时允许兜底归入，多账号时拒绝）
            make_usage_ev("c-anon", "claude", None, "claude-opus-4-6", in_win, 500, 100),
            // antigravity: claude 归 3p 池，gemini 归 gemini 池
            make_usage_ev("ag-3p", "antigravity", None, "claude-sonnet-4-6", in_win, 3_000, 1_000),
            make_usage_ev("ag-gem", "antigravity", None, "gemini-2.5-pro", in_win, 7_000, 1_000),
            // gemini: pro / flash / flash-lite
            make_usage_ev("g-pro", "gemini", None, "gemini-2.5-pro", in_win, 5_000, 500),
            make_usage_ev("g-flash", "gemini", None, "gemini-2.5-flash", in_win, 2_000, 500),
            make_usage_ev("g-lite", "gemini", None, "gemini-2.5-flash-lite", in_win, 1_000, 200),
            // zcode
            make_usage_ev("z-1", "zcode", None, "glm-4.7", in_win, 3_000, 1_000),
        ],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;

    // Claude 单账号模式：opus 桶应命中 c-opus(12000) + c-anon(600) = 12600，sonnet 桶命中 5000
    let claude_win = store.quota_window_usage(&QuotaWindowUsageRequest {
        agent: String::from("claude"),
        account_key: Some(String::from("alice@example.com")),
        machine_ids: vec![String::from("m-q")],
        now_ms: Some(now_ms),
        buckets: vec![
            QuotaWindowUsageBucketSpec {
                id: String::from("opus_5h"),
                group: None,
                label: Some(String::from("Opus")),
                window: QuotaWindowKind::FiveHours,
                window_minutes: Some(300),
                resets_at_ms: Some(now_ms + 2 * 3_600_000),
                idle: false,
            },
            QuotaWindowUsageBucketSpec {
                id: String::from("sonnet_5h"),
                group: None,
                label: Some(String::from("Sonnet")),
                window: QuotaWindowKind::FiveHours,
                window_minutes: Some(300),
                resets_at_ms: Some(now_ms + 2 * 3_600_000),
                idle: false,
            },
        ],
    })?;
    let opus_res = claude_win.buckets.first().ok_or("missing opus bucket")?;
    assert!(opus_res.supported);
    assert_eq!(opus_res.real_usage, 12_600);
    assert!(opus_res.account_matched && opus_res.fallback_matched);
    let sonnet_res = claude_win.buckets.get(1).ok_or("missing sonnet bucket")?;
    assert_eq!(sonnet_res.real_usage, 5_000);

    // 新增第二个 Claude 账号后，匿名事件不再兜底归入 alice@example.com（避免多账号重复计数）
    store.apply_quota_report(&QuotaReportRequest {
        machine_id: String::from("m-q"),
        machine_name: String::from("Quota Box"),
        platform: String::from("linux"),
        reported_at_ms: now_ms + 70_000,
        full_snapshot: false,
        snapshots: vec![AgentQuotaSnapshot {
            machine_id: String::from("m-q"),
            machine_name: None,
            machine_online: true,
            agent: String::from("claude"),
            account_key: String::from("bob@example.com"),
            account_label: None,
            plan_tier: None,
            source: String::from("oauth"),
            status: QuotaStatus::Ok,
            error_reason: None,
            buckets: Vec::new(),
            captured_at_ms: now_ms + 70_000,
            updated_at_ms: now_ms + 70_000,
        }],
        diagnostics: Vec::new(),
    })?;
    let claude_multi = store.quota_window_usage(&QuotaWindowUsageRequest {
        agent: String::from("claude"),
        account_key: Some(String::from("alice@example.com")),
        machine_ids: vec![String::from("m-q")],
        now_ms: Some(now_ms),
        buckets: vec![QuotaWindowUsageBucketSpec {
            id: String::from("opus_5h"),
            group: None,
            label: Some(String::from("Opus")),
            window: QuotaWindowKind::FiveHours,
            window_minutes: Some(300),
            resets_at_ms: Some(now_ms + 2 * 3_600_000),
            idle: false,
        }],
    })?;
    let opus_multi = claude_multi.buckets.first().ok_or("missing multi opus")?;
    assert_eq!(opus_multi.real_usage, 12_000, "多账号模式下不应再把空 account_key 兜底计入");
    assert!(!opus_multi.fallback_matched);

    // Antigravity: claude/gpt 池 vs gemini 池
    let ag_win = store.quota_window_usage(&QuotaWindowUsageRequest {
        agent: String::from("antigravity"),
        account_key: None,
        machine_ids: vec![String::from("m-q")],
        now_ms: Some(now_ms),
        buckets: vec![
            QuotaWindowUsageBucketSpec {
                id: String::from("3p_pool"),
                group: Some(String::from("Claude / GPT")),
                label: None,
                window: QuotaWindowKind::FiveHours,
                window_minutes: Some(300),
                resets_at_ms: Some(now_ms + 3_600_000),
                idle: false,
            },
            QuotaWindowUsageBucketSpec {
                id: String::from("gemini_pool"),
                group: Some(String::from("Gemini Pro")),
                label: None,
                window: QuotaWindowKind::FiveHours,
                window_minutes: Some(300),
                resets_at_ms: Some(now_ms + 3_600_000),
                idle: false,
            },
        ],
    })?;
    assert_eq!(ag_win.buckets.first().map(|b| b.real_usage), Some(4_000));
    assert_eq!(ag_win.buckets.get(1).map(|b| b.real_usage), Some(8_000));

    // Gemini: pro / flash / lite 严格区分
    let gem_win = store.quota_window_usage(&QuotaWindowUsageRequest {
        agent: String::from("gemini"),
        account_key: None,
        machine_ids: vec![String::from("m-q")],
        now_ms: Some(now_ms),
        buckets: vec![
            QuotaWindowUsageBucketSpec {
                id: String::from("pro"),
                group: None,
                label: Some(String::from("Gemini Pro")),
                window: QuotaWindowKind::Daily,
                window_minutes: Some(1440),
                resets_at_ms: Some(now_ms + 6 * 3_600_000),
                idle: false,
            },
            QuotaWindowUsageBucketSpec {
                id: String::from("flash"),
                group: None,
                label: Some(String::from("Gemini Flash")),
                window: QuotaWindowKind::Daily,
                window_minutes: Some(1440),
                resets_at_ms: Some(now_ms + 6 * 3_600_000),
                idle: false,
            },
            QuotaWindowUsageBucketSpec {
                id: String::from("flash_lite"),
                group: None,
                label: Some(String::from("Flash Lite")),
                window: QuotaWindowKind::Daily,
                window_minutes: Some(1440),
                resets_at_ms: Some(now_ms + 6 * 3_600_000),
                idle: false,
            },
        ],
    })?;
    assert_eq!(gem_win.buckets.first().map(|b| b.real_usage), Some(5_500));
    assert_eq!(gem_win.buckets.get(1).map(|b| b.real_usage), Some(2_500));
    assert_eq!(gem_win.buckets.get(2).map(|b| b.real_usage), Some(1_200));

    // ZCode: time_limit 桶（MCP 次数限额）必须跳过（supported = false）
    let zcode_win = store.quota_window_usage(&QuotaWindowUsageRequest {
        agent: String::from("zcode"),
        account_key: None,
        machine_ids: vec![String::from("m-q")],
        now_ms: Some(now_ms),
        buckets: vec![
            QuotaWindowUsageBucketSpec {
                id: String::from("time_limit_mcp"),
                group: None,
                label: Some(String::from("MCP Limit")),
                window: QuotaWindowKind::Monthly,
                window_minutes: None,
                resets_at_ms: Some(now_ms + 86_400_000),
                idle: false,
            },
            QuotaWindowUsageBucketSpec {
                id: String::from("tokens_5h"),
                group: None,
                label: Some(String::from("5h Tokens")),
                window: QuotaWindowKind::FiveHours,
                window_minutes: Some(300),
                resets_at_ms: Some(now_ms + 3_600_000),
                idle: false,
            },
        ],
    })?;
    assert_eq!(zcode_win.buckets.first().map(|b| b.supported), Some(false));
    assert_eq!(zcode_win.buckets.get(1).map(|b| b.real_usage), Some(4_000));
    Ok(())
}

#[test]
fn commands_ssrf_serial_lease_self_update_online_confirm_and_expiry() -> TestResult {
    // 1. SSRF URL 校验
    validate_release_download_url("")?;
    validate_release_download_url("/api/v2/releases/download")?;
    validate_release_download_url("/api/v2/releases/download?os=linux&arch=amd64")?;
    validate_release_download_url("/api/v1/releases/download?tag=v2.0.0")?;
    for bad in [
        "https://evil.example.com/api/v2/releases/download",
        "//evil.example.com/api/v2/releases/download",
        "/api/v2/releases/download/../../etc/passwd",
        "/api/v2/releases/download?x=%2e%2e/secret",
        "/api/v2/releases/download#frag",
        "/api/v2/releases/download\\evil",
        "/api/v2/releases/download?a=1 2",
        "/api/v3/releases/download",
    ] {
        assert!(
            matches!(
                validate_release_download_url(bad),
                Err(StoreError::InvalidInput(_))
            ),
            "应拒绝危险 download_url: {bad}"
        );
    }

    let store = SqliteStore::open_in_memory()?;

    // 2. 非法 download_url 入队直接拒绝
    let bad_req = EnqueueCommandRequest {
        app: String::from(COMMAND_APP_MONITOR),
        command_type: CommandType::SelfUpdate,
        payload: CommandPayload {
            download_url: Some(String::from("https://attacker.tld/bin")),
            ..CommandPayload::default()
        },
    };
    assert!(matches!(
        store.enqueue_command("m-cmd", &bad_req),
        Err(StoreError::InvalidInput(_))
    ));

    // 3. 入队 self_update，重复入队必须返回 UpgradeInProgress
    let upd_req = EnqueueCommandRequest {
        app: String::from(COMMAND_APP_MONITOR),
        command_type: CommandType::SelfUpdate,
        payload: CommandPayload {
            target_version: Some(String::from("v2.5.0")),
            download_url: Some(String::from("/api/v2/releases/download?tag=v2.5.0")),
            sha256: Some(String::from("abc123def456")),
            ..CommandPayload::default()
        },
    };
    let upd_cmd = store.enqueue_command("m-cmd", &upd_req)?;
    assert_eq!(upd_cmd.status, CommandStatus::Queued);
    assert_eq!(upd_cmd.stage, Some(CommandStage::Queued));

    let dup_err = store.enqueue_command("m-cmd", &upd_req);
    match dup_err {
        Err(StoreError::UpgradeInProgress(existing)) => assert_eq!(existing.id, upd_cmd.id),
        other => return Err(format!("expected UpgradeInProgress, got {other:?}").into()),
    }

    // 同时允许入队非 self_update 运维命令，但 pull_commands 必须严格单机串行
    let refresh_cmd = store.enqueue_command(
        "m-cmd",
        &EnqueueCommandRequest {
            app: String::from(COMMAND_APP_MONITOR),
            command_type: CommandType::RefreshQuota,
            payload: CommandPayload::default(),
        },
    )?;
    assert_eq!(store.count_pending_commands("m-cmd")?, 2);

    // 首次拉取只返回 1 条（upd_cmd），且状态变为 running
    let pulled1 = store.pull_commands("m-cmd", 5)?;
    assert_eq!(pulled1.len(), 1);
    assert_eq!(pulled1.first().map(|c| c.id.as_str()), Some(upd_cmd.id.as_str()));
    assert_eq!(pulled1.first().map(|c| c.status), Some(CommandStatus::Running));

    // running 期间再次拉取必须返回空（严格串行）
    assert!(store.pull_commands("m-cmd", 5)?.is_empty());

    // 4. 进度上报：progress 钳制 0..=100，续约租期
    let prog = store.update_command_progress(
        &upd_cmd.id,
        &CommandProgressRequest {
            machine_id: String::from("m-cmd"),
            stage: CommandStage::Downloading,
            stage_message: Some(String::from("下载中 60%")),
            progress: 150,
            extend_sec: Some(120),
            result_json: None,
        },
    )?;
    assert_eq!(prog.stage, Some(CommandStage::Downloading));
    assert_eq!(prog.progress, 100);
    assert!(prog.lease_until_ms.is_some());

    // 5. complete_command 携带 restart_scheduled=true -> 延迟进入 running / awaiting_online
    let deferred = store.complete_command(
        &upd_cmd.id,
        &CommandResultRequest {
            machine_id: String::from("m-cmd"),
            status: CommandStatus::Succeeded,
            stage: Some(CommandStage::Restarting),
            stage_message: Some(String::from("即将重启")),
            error_message: None,
            result_json: Some(String::from(
                r#"{"from_version":"v2.4.0","to_version":"v2.5.0","sha256":"abc123def456","restart_scheduled":true}"#,
            )),
        },
    )?;
    assert_eq!(deferred.status, CommandStatus::Running);
    assert_eq!(deferred.stage, Some(CommandStage::AwaitingOnline));

    // 版本与 sha 不匹配时不得提前确认
    let confirm_now = now_timestamp_ms();
    assert!(store
        .confirm_self_update_online("m-cmd", Some("v2.4.0"), Some("oldsha"), confirm_now)?
        .is_none());

    // 新版本上线（支持去 v 前缀 semver 或 sha256 精确匹配）-> 自动转为 Succeeded / Completed
    let confirmed = store
        .confirm_self_update_online("m-cmd", Some("2.5.0"), Some("abc123def456"), confirm_now)?
        .ok_or("expected self_update confirmation")?;
    assert_eq!(confirmed.status, CommandStatus::Succeeded);
    assert_eq!(confirmed.stage, Some(CommandStage::Completed));
    assert_eq!(confirmed.progress, 100);

    // 自更新完成后，第 2 条排队命令 refresh_cmd 才会被拉出
    let pulled2 = store.pull_commands("m-cmd", 5)?;
    assert_eq!(pulled2.len(), 1);
    assert_eq!(
        pulled2.first().map(|c| c.id.as_str()),
        Some(refresh_cmd.id.as_str())
    );

    // 6. expire_commands：超期 queued 与超租期 running 全部标记 TimedOut
    let future_ms = now_timestamp_ms()
        + COMMAND_QUEUED_TIMEOUT_MS
        + SELF_UPDATE_AWAITING_ONLINE_MS
        + 60_000;
    let expired = store.expire_commands(future_ms)?;
    assert_eq!(expired.len(), 1);
    assert_eq!(
        expired.first().map(|c| c.status),
        Some(CommandStatus::TimedOut)
    );
    let listed = store.list_commands(&CommandListQuery {
        machine_id: Some(String::from("m-cmd")),
        ..CommandListQuery::default()
    })?;
    assert_eq!(listed.len(), 2);
    assert_eq!(store.get_command(&upd_cmd.id)?.status, CommandStatus::Succeeded);
    Ok(())
}
