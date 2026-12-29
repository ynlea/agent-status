//! MCP 网关配置/令牌/可见性/同步包/导入/调用分析 + Skills 仓库/源密钥回退/SAVEPOINT 导入/内容寻址包存储测试。

use std::collections::BTreeMap;

use core_types::common::now_timestamp_ms;
use core_types::mcp::{
    McpAgentVisibilityBatchItem, McpAgentVisibilityBatchRequest, McpAgentVisibilityRules,
    McpAnalyticsQuery, McpCallStatus, McpCallSummary, McpCallsQuery, McpDeviceOverride,
    McpEntryTokenUpsertRequest, McpGatewayReportRequest, McpGatewaySettings, McpGatewayState,
    McpImportCommitRequest, McpImportCommitSecret, McpMachineSummary, McpOverrideScope, McpProject,
    McpSleepPolicy, McpToolFilterRules, McpToolOverride, McpTransport, McpUpstreamTemplate,
    MCP_SCOPE_GLOBAL,
};
use core_types::skill::{
    SkillAssignment, SkillAuditSummary, SkillImportCommitItem, SkillImportCommitRequest,
    SkillImportItemStatus, SkillMachineStatus, SkillOrigin, SkillRecord, SkillReportRequest,
    SkillScope, SkillSettings, SkillSource, SkillSourceAuthType, SkillSourceKind, SkillSyncState,
};
use sha2::{Digest, Sha256};
use store::{McpStore, SkillStore, SqliteStore, StoreError};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn make_upstream(id: &str, scope: Option<&str>) -> McpUpstreamTemplate {
    McpUpstreamTemplate {
        id: id.to_owned(),
        scope: scope.map(str::to_owned),
        title: Some(format!("Service {id}")),
        description: Some(String::from("test upstream")),
        icon: None,
        transport: McpTransport::Stdio,
        command: Some(String::from("npx")),
        args: vec![String::from("-y"), format!("mcp-{id}")],
        env: BTreeMap::new(),
        cwd: None,
        url: None,
        headers: BTreeMap::new(),
        share_scope: None,
        tools: McpToolFilterRules::default(),
        agents: McpAgentVisibilityRules::default(),
        startup_timeout_sec: 20,
        enabled: true,
        sleep_policy: McpSleepPolicy::OnDemand,
        idle_sleep_sec: Some(300),
        managed: None,
        updated_at_ms: None,
    }
}

fn make_skill_record(id: &str, slug: &str, scope: SkillScope) -> SkillRecord {
    let now = now_timestamp_ms();
    SkillRecord {
        id: id.to_owned(),
        slug: slug.to_owned(),
        name: format!("Skill {slug}"),
        description: Some(String::from("test skill")),
        license: Some(String::from("MIT")),
        compatibility: None,
        allowed_tools: Vec::new(),
        metadata: BTreeMap::new(),
        extensions: BTreeMap::new(),
        scope,
        machine_id: None,
        project_id: None,
        tags: vec![String::from("rust")],
        deploy_mode: None,
        enabled: true,
        bundle_sha256: None,
        tree_sha256: None,
        version: Some(String::from("1.0.0")),
        file_count: 1,
        total_bytes: 128,
        files: Vec::new(),
        origin: SkillOrigin::default(),
        audit: SkillAuditSummary::default(),
        update_available: false,
        latest_remote_ref: None,
        latest_remote_commit: None,
        last_checked_at_ms: None,
        created_at_ms: now,
        updated_at_ms: now,
    }
}

#[test]
fn mcp_full_lifecycle_tokens_visibility_sync_import_and_analytics() -> TestResult {
    // 1. 未设置主密钥时写密钥库必须返回 SecretKeyMissing
    let no_key_store = SqliteStore::open_in_memory()?;
    assert!(matches!(
        no_key_store.upsert_mcp_secret(MCP_SCOPE_GLOBAL, "API_KEY", None, "secret"),
        Err(StoreError::SecretKeyMissing)
    ));

    let store = SqliteStore::open_in_memory()?.with_secret_key("mcp-master-secret-key")?;
    let snap0 = store.get_mcp_config_snapshot()?;
    assert_eq!(snap0.version, 1);

    // 2. Settings / Upstreams / Projects / DeviceOverride / ToolOverrides CRUD
    let (settings, v_set) = store.update_mcp_settings(&McpGatewaySettings {
        call_log_retention_days: 7,
        ..McpGatewaySettings::default()
    })?;
    assert!(v_set > snap0.version);
    assert_eq!(settings.call_log_retention_days, 7);

    let (up_saved, v_up) = store.upsert_mcp_upstream(&make_upstream("context7", Some("global")))?;
    assert!(v_up > v_set);
    assert_eq!(up_saved.id, "context7");

    let (proj, _) = store.upsert_mcp_project(&McpProject {
        id: String::from("proj-1"),
        name: String::from("Agent Status"),
        description: None,
        note: None,
        color: None,
        disabled_tools: vec![String::from("context7__danger")],
        upstreams: vec![make_upstream("proj-db", Some("proj-1"))],
        updated_at_ms: None,
    })?;
    assert_eq!(proj.upstreams.len(), 1);

    let mut dev_ov = McpDeviceOverride {
        machine_id: String::from("m-mcp"),
        enabled: Some(true),
        local_upstreams: vec![make_upstream("local-fs", None)],
        ..McpDeviceOverride::default()
    };
    dev_ov
        .project_roots
        .insert(String::from("proj-1"), String::from("/work/agent-status"));
    store.upsert_mcp_device_override(&dev_ov)?;

    store.upsert_mcp_tool_override(&McpToolOverride {
        service_id: String::from("global/context7"),
        original_tool_name: String::from("query-docs"),
        scope_type: McpOverrideScope::Default,
        scope_id: None,
        alias_suffix: Some(String::from("docs")),
        description: Some(String::from("查询文档")),
        updated_at_ms: 0,
    })?;
    assert_eq!(store.list_mcp_tool_overrides(Some("global/context7"))?.len(), 1);

    // 3. Secrets 加密 + machine:<id> 覆盖 global
    store.upsert_mcp_secret(MCP_SCOPE_GLOBAL, "GITHUB_TOKEN", Some("global"), "ghp_global_123456")?;
    store.upsert_mcp_secret(MCP_SCOPE_GLOBAL, "SHARED_ONLY", None, "shared_val_9999")?;
    store.upsert_mcp_secret("machine:m-mcp", "GITHUB_TOKEN", Some("local"), "ghp_local_override_789")?;
    let metas = store.list_mcp_secrets(None)?;
    assert_eq!(metas.len(), 3);
    assert!(metas.iter().all(|m| m.has_value && !m.masked_hint.contains("123456")));

    // 4. Entry Tokens: qy_ent_* 创建 / 列表隐藏明文 / reveal 解密 / rotate / ensure_default
    let (tok1, _) = store.create_mcp_entry_token(
        &McpEntryTokenUpsertRequest {
            name: String::from("Claude Desktop"),
            agent: Some(String::from("claude")),
            client_kind: Some(String::from("claude")),
            color: None,
            machine_id: None,
        },
        true,
    )?;
    let raw1 = tok1.token.clone().ok_or("create should return raw token")?;
    assert!(raw1.starts_with("qy_ent_"));
    assert!(tok1.is_default, "显式 is_default=true 应设为默认令牌");

    let (tok2, _) = store.create_mcp_entry_token(
        &McpEntryTokenUpsertRequest {
            name: String::from("Codex CLI"),
            agent: Some(String::from("codex")),
            client_kind: Some(String::from("codex")),
            color: None,
            machine_id: None,
        },
        false,
    )?;
    assert!(!tok2.is_default);

    let listed_tokens = store.list_mcp_entry_tokens()?;
    assert_eq!(listed_tokens.len(), 2);
    assert!(listed_tokens.iter().all(|t| t.token.is_none()), "列表不得暴露令牌明文");

    let revealed = store.reveal_mcp_entry_token(&tok1.id)?;
    assert_eq!(revealed.token.as_deref(), Some(raw1.as_str()));

    let (rotated, _) = store.rotate_mcp_entry_token(&tok1.id)?;
    let raw1_new = rotated.token.clone().ok_or("rotate should return new token")?;
    assert_ne!(raw1, raw1_new);

    let (def_tok, _, created_def) = store.ensure_default_mcp_entry_token()?;
    assert!(!created_def);
    assert_eq!(def_tok.id, tok1.id);

    // 5. batch_update_mcp_agent_visibility（同时覆盖全局上游与设备本地上游）
    let vis_resp = store.batch_update_mcp_agent_visibility(&McpAgentVisibilityBatchRequest {
        client_id: String::from("claude"),
        items: vec![
            McpAgentVisibilityBatchItem {
                scope: Some(String::from("global")),
                machine_id: None,
                upstream_id: String::from("context7"),
                enabled: false,
                clear_device_override: false,
            },
            McpAgentVisibilityBatchItem {
                scope: Some(String::from("device_local")),
                machine_id: Some(String::from("m-mcp")),
                upstream_id: String::from("local-fs"),
                enabled: false,
                clear_device_override: false,
            },
        ],
    })?;
    assert!(vis_resp.ok);
    assert_eq!(vis_resp.updated_upstreams.len(), 1);
    assert_eq!(vis_resp.updated_overrides.len(), 1);
    let u_vis = vis_resp.updated_upstreams.first().ok_or("missing updated upstream")?;
    assert!(u_vis.agents.deny.contains(&String::from("claude")));

    // 5b. 单机作用域代理可见性覆写：写入不改变全局基线，且支持按代理精准清除
    let dev_vis = store.batch_update_mcp_agent_visibility(&McpAgentVisibilityBatchRequest {
        client_id: String::from("codex"),
        items: vec![McpAgentVisibilityBatchItem {
            scope: Some(String::from("global")),
            machine_id: Some(String::from("m-mcp")),
            upstream_id: String::from("context7"),
            enabled: false,
            clear_device_override: false,
        }],
    })?;
    assert!(dev_vis.ok);
    assert!(dev_vis.updated_upstreams.is_empty());
    assert_eq!(dev_vis.updated_overrides.len(), 1);
    let ov_after_set = dev_vis
        .updated_overrides
        .first()
        .and_then(|o| o.upstream_overrides.get("global/context7"))
        .ok_or("missing upstream agent_override")?;
    assert_eq!(ov_after_set.agent_overrides.get("codex"), Some(&false));

    let dev_clear = store.batch_update_mcp_agent_visibility(&McpAgentVisibilityBatchRequest {
        client_id: String::from("codex"),
        items: vec![McpAgentVisibilityBatchItem {
            scope: Some(String::from("global")),
            machine_id: Some(String::from("m-mcp")),
            upstream_id: String::from("context7"),
            enabled: true,
            clear_device_override: true,
        }],
    })?;
    assert!(dev_clear.ok);
    assert_eq!(dev_clear.updated_overrides.len(), 1);
    assert!(dev_clear
        .updated_overrides
        .first()
        .and_then(|o| o.upstream_overrides.get("global/context7"))
        .is_none());

    // 6. build_mcp_sync_envelope：机器级密钥覆盖全局 + 稳定 config_hash（不随 generated_at_ms 变化）
    let env1 = store.build_mcp_sync_envelope("m-mcp")?;
    let env2 = store.build_mcp_sync_envelope("m-mcp")?;
    assert_eq!(env1.config_hash, env2.config_hash);
    assert_eq!(
        env1.resolved_secrets.get("GITHUB_TOKEN").map(String::as_str),
        Some("ghp_local_override_789")
    );
    assert_eq!(
        env1.resolved_secrets.get("SHARED_ONLY").map(String::as_str),
        Some("shared_val_9999")
    );

    // 7. commit_mcp_import：不覆盖跳过 + overwrite=true 更新
    let imp_req = McpImportCommitRequest {
        machine_id: String::from("m-mcp"),
        overwrite: false,
        global_upstreams: vec![
            make_upstream("context7", Some("global")), // 已存在 -> skip
            make_upstream("fetch-srv", Some("global")), // 新增 -> create
        ],
        device_local_upstreams: vec![make_upstream("local-extra", None)],
        project_upstreams: Vec::new(),
        secrets: vec![McpImportCommitSecret {
            name: String::from("IMPORTED_KEY"),
            scope: Some(String::from("global")),
            description: Some(String::from("imported")),
            value: String::from("imp-secret-value"),
        }],
    };
    let imp_res = store.commit_mcp_import(&imp_req)?;
    assert_eq!(imp_res.created, 2);
    assert_eq!(imp_res.skipped, 1);
    assert_eq!(imp_res.secrets_created, 1);

    // 8. apply_mcp_gateway_report + list_mcp_machines / detail / calls / delete / analytics 全 6 维
    let now_ms = now_timestamp_ms();
    let calls = vec![
        McpCallSummary {
            call_id: String::from("c-1"),
            machine_id: String::from("m-mcp"),
            machine_name: Some(String::from("MCP Box")),
            session_id: Some(String::from("s1")),
            agent_session_id: Some(String::from("as1")),
            client_name: Some(String::from("Claude Code")),
            client_kind: Some(String::from("claude")),
            token_name: Some(String::from("Claude Desktop")),
            project_id: Some(String::from("proj-1")),
            upstream_id: String::from("context7"),
            service_id: String::from("global:context7"),
            tool_name: String::from("context7__docs"),
            original_tool_name: Some(String::from("query-docs")),
            status: McpCallStatus::Ok,
            duration_ms: 100,
            error_summary: None,
            has_detail: true,
            request_bytes: 200,
            response_bytes: 800,
            occurred_at_ms: now_ms - 60_000,
        },
        McpCallSummary {
            call_id: String::from("c-2"),
            machine_id: String::from("m-mcp"),
            machine_name: Some(String::from("MCP Box")),
            session_id: Some(String::from("s1")),
            agent_session_id: Some(String::from("as1")),
            client_name: Some(String::from("Claude Code")),
            client_kind: Some(String::from("claude")),
            token_name: Some(String::from("Claude Desktop")),
            project_id: Some(String::from("proj-1")),
            upstream_id: String::from("context7"),
            service_id: String::from("global:context7"),
            tool_name: String::from("context7__docs"),
            original_tool_name: Some(String::from("query-docs")),
            status: McpCallStatus::Failed,
            duration_ms: 900,
            error_summary: Some(String::from("timeout")),
            has_detail: false,
            request_bytes: 150,
            response_bytes: 0,
            occurred_at_ms: now_ms - 30_000,
        },
        // 一条超过 7 天保留期的旧记录 -> 应被自动清理
        McpCallSummary {
            call_id: String::from("c-expired"),
            machine_id: String::from("m-mcp"),
            machine_name: Some(String::from("MCP Box")),
            session_id: None,
            agent_session_id: None,
            client_name: None,
            client_kind: Some(String::from("codex")),
            token_name: None,
            project_id: None,
            upstream_id: String::from("fetch-srv"),
            service_id: String::from("global:fetch-srv"),
            tool_name: String::from("fetch-srv__get"),
            original_tool_name: Some(String::from("get")),
            status: McpCallStatus::Ok,
            duration_ms: 50,
            error_summary: None,
            has_detail: false,
            request_bytes: 100,
            response_bytes: 100,
            occurred_at_ms: now_ms - 10 * 86_400_000,
        },
    ];
    let (calls_accepted, _) = store.apply_mcp_gateway_report(&McpGatewayReportRequest {
        machine_id: String::from("m-mcp"),
        machine_name: Some(String::from("MCP Box")),
        platform: Some(String::from("linux")),
        reported_at_ms: now_ms,
        summary: McpMachineSummary {
            enabled: true,
            state: McpGatewayState::Running,
            config_version: env1.version,
            upstream_count: 2,
            running_upstreams: 2,
            updated_at_ms: now_ms,
            ..McpMachineSummary::default()
        },
        upstreams: Vec::new(),
        active_sessions: Vec::new(),
        calls,
        client_statuses: Vec::new(),
    })?;
    assert_eq!(calls_accepted, 3);

    let overview = store.list_mcp_machines()?;
    assert_eq!(overview.machines.len(), 1);
    let detail = store.get_mcp_machine_detail("m-mcp")?;
    assert_eq!(detail.summary.state, McpGatewayState::Running);

    // 保留期 7 天已清理 c-expired，剩余 2 条
    let calls_list = store.list_mcp_calls(&McpCallsQuery {
        machine_id: Some(String::from("m-mcp")),
        ..McpCallsQuery::default()
    })?;
    assert_eq!(calls_list.total, 2);
    assert_eq!(calls_list.counts.ok, 1);
    assert_eq!(calls_list.counts.failed, 1);

    // 全部 6 种 analytics 分组维度（tool / upstream / project / client / machine / day）+ P95 校验 + 非法维度拒绝
    for dim in ["tool", "upstream", "project", "client", "machine", "day"] {
        let an = store.mcp_analytics(&McpAnalyticsQuery {
            from_ms: now_ms - 86_400_000,
            to_ms: now_ms + 60_000,
            group_by: Some(dim.to_owned()),
            ..McpAnalyticsQuery::default()
        })?;
        assert_eq!(an.counts.all, 2, "dim {dim}");
        let g = an.groups.first().ok_or("expected analytics group")?;
        assert_eq!(g.call_count, 2);
        assert_eq!(g.p95_duration_ms, 900);
    }
    assert!(matches!(
        store.mcp_analytics(&McpAnalyticsQuery {
            from_ms: now_ms - 86_400_000,
            to_ms: now_ms + 60_000,
            group_by: Some(String::from("invalid_dim")),
            ..McpAnalyticsQuery::default()
        }),
        Err(StoreError::InvalidInput(_))
    ));

    let deleted = store.delete_mcp_calls(Some("m-mcp"), Some(now_ms - 45_000))?;
    assert_eq!(deleted, 1);
    Ok(())
}

#[test]
fn skills_lifecycle_vault_fallback_savepoint_import_and_disk_bundles() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("skills.db");
    let store = SqliteStore::open(&db_path)?.with_secret_key("skills-master-secret")?;

    // 1. Settings / Records / Assignments CRUD
    let (settings, v1) = store.update_skill_settings(&SkillSettings {
        auto_check_updates: true,
        ..SkillSettings::default()
    })?;
    assert!(v1 >= 2);
    assert!(settings.auto_check_updates);

    let rec = make_skill_record("sk-1", "rust-review", SkillScope::Global);
    let (saved_rec, v2) = store.upsert_skill_record(&rec)?;
    assert!(v2 > v1);
    assert_eq!(saved_rec.slug, "rust-review");

    let (asgn, _) = store.upsert_skill_assignment(&SkillAssignment {
        id: None,
        skill_id: String::from("sk-1"),
        machine_id: Some(String::from("m-sk")),
        client_id: String::from("claude"),
        target_key: None,
        scope: SkillScope::Global,
        project_id: None,
        enabled: true,
        deploy_mode: None,
        clear_machine_overrides: false,
        updated_at_ms: None,
    })?;
    assert_eq!(asgn.skill_id, "sk-1");

    // 2. SkillSource 凭据解析：直存加密令牌优先，缺省回退 MCP global 密钥库
    store.upsert_mcp_secret(MCP_SCOPE_GLOBAL, "GIT_PAT", None, "vault-pat-999")?;
    let now = now_timestamp_ms();
    let src_direct = SkillSource {
        id: String::from("src-direct"),
        name: String::from("Direct Repo"),
        kind: SkillSourceKind::Git,
        repo_url: String::from("https://github.com/org/skills.git"),
        default_branch: Some(String::from("main")),
        subpath: None,
        secret_name: Some(String::from("GIT_PAT")),
        auth_type: SkillSourceAuthType::Token,
        allow_private_net: false,
        fetcher_machine_id: None,
        enabled: true,
        description: None,
        last_synced_at_ms: None,
        last_error: None,
        created_at_ms: now,
        updated_at_ms: now,
    };
    store.upsert_skill_source(&src_direct, Some("direct-token-123"))?;
    assert_eq!(
        store.resolve_skill_source_token("src-direct", Some("m-sk"))?.as_deref(),
        Some("direct-token-123")
    );

    let mut src_fallback = src_direct.clone();
    src_fallback.id = String::from("src-fallback");
    src_fallback.name = String::from("Vault Fallback Repo");
    store.upsert_skill_source(&src_fallback, None)?;
    assert_eq!(
        store.resolve_skill_source_token("src-fallback", Some("m-sk"))?.as_deref(),
        Some("vault-pat-999"),
        "未直存 token 时应回退读取 MCP 全局密钥库"
    );

    // 3. build_skill_sync_envelope 稳定哈希
    let env1 = store.build_skill_sync_envelope("m-sk")?;
    let env2 = store.build_skill_sync_envelope("m-sk")?;
    assert_eq!(env1.config_hash, env2.config_hash);
    assert_eq!(env1.skills.len(), 1);
    assert_eq!(env1.assignments.len(), 1);

    // 4. commit_skill_import：SAVEPOINT 单条隔离（有效项成功提交，非法项局部回滚并记录 failed）
    let mut bad_rec = make_skill_record("sk-bad", "INVALID SLUG!!!", SkillScope::Global);
    bad_rec.slug = String::from("INVALID SLUG!!!");
    let good_rec = make_skill_record("sk-good", "go-lint", SkillScope::Global);
    let imp = store.commit_skill_import(&SkillImportCommitRequest {
        machine_id: String::from("m-sk"),
        items: vec![
            SkillImportCommitItem {
                candidate_id: Some(String::from("cand-ok")),
                record: good_rec,
                assignments: Vec::new(),
                overwrite: false,
                bundle_sha256: None,
            },
            SkillImportCommitItem {
                candidate_id: Some(String::from("cand-bad")),
                record: bad_rec,
                assignments: Vec::new(),
                overwrite: false,
                bundle_sha256: None,
            },
        ],
    })?;
    assert_eq!(imp.created, 1);
    assert_eq!(imp.failed, 1);
    assert_eq!(
        imp.items.first().map(|it| it.status),
        Some(SkillImportItemStatus::Created)
    );
    assert_eq!(
        imp.items.get(1).map(|it| it.status),
        Some(SkillImportItemStatus::Failed)
    );
    assert_eq!(store.get_skill_record("sk-good")?.slug, "go-lint");
    assert!(matches!(
        store.get_skill_record("sk-bad"),
        Err(StoreError::SkillNotFound(_))
    ));

    // 5. apply_skill_report + list_skill_machines
    let rep_ver = store.apply_skill_report(&SkillReportRequest {
        machine_id: String::from("m-sk"),
        machine_name: Some(String::from("Skill Host")),
        platform: Some(String::from("linux")),
        reported_at_ms: now,
        status: SkillMachineStatus {
            machine_id: String::from("m-sk"),
            machine_name: Some(String::from("Skill Host")),
            platform: Some(String::from("linux")),
            online: true,
            sync_state: SkillSyncState::Synced,
            config_version: env1.version,
            config_hash: Some(env1.config_hash),
            central_store_dir: None,
            managed_skill_count: 2,
            deployed_count: 2,
            unmanaged_count: 0,
            conflict_count: 0,
            snapshot_count: 1,
            pending_bundles: Vec::new(),
            clients: Vec::new(),
            universal_dir: None,
            conflicts: Vec::new(),
            last_error: None,
            last_synced_at_ms: Some(now),
            updated_at_ms: now,
        },
    })?;
    assert!(rep_ver >= env1.version);
    assert_eq!(store.list_skill_machines()?.machines.len(), 1);

    // 6. 磁盘内容寻址包存储（put / reuse / sha 校验 / has / get）+ 内存回退
    let payload = b"fake-tar-gz-bundle-payload-v2";
    let sha = hex::encode(Sha256::digest(payload));
    assert!(!store.has_skill_bundle(&sha));
    let (stored_sha1, reused1) = store.put_skill_bundle(Some(&sha), payload)?;
    assert_eq!(stored_sha1, sha);
    assert!(!reused1);
    assert!(store.has_skill_bundle(&sha));
    assert!(dir
        .path()
        .join("skill-bundles")
        .join(format!("{sha}.tar.gz"))
        .is_file());
    let (stored_sha2, reused2) = store.put_skill_bundle(Some(&sha), payload)?;
    assert_eq!(stored_sha2, sha);
    assert!(reused2, "相同 sha256 重复写入应返回 reused=true");
    assert_eq!(store.get_skill_bundle(&sha)?, payload.to_vec());

    // sha256 不匹配必须报错拒绝
    let wrong_sha = "0".repeat(64);
    assert!(matches!(
        store.put_skill_bundle(Some(&wrong_sha), payload),
        Err(StoreError::InvalidInput(_))
    ));

    // 内存库 bundle 回退路径同样正常工作
    let mem_store = SqliteStore::open_in_memory()?;
    assert!(!mem_store.put_skill_bundle(Some(&sha), payload)?.1);
    assert!(mem_store.put_skill_bundle(Some(&sha), payload)?.1);
    assert_eq!(mem_store.get_skill_bundle(&sha)?, payload.to_vec());
    Ok(())
}

#[test]
fn mcp_delete_guards_and_full_crud_methods() -> TestResult {
    let store = SqliteStore::open_in_memory()?;
    store.set_secret_master_key("runtime-configured-master-key")?;
    assert_eq!(store.get_mcp_config_version()?, 1);

    // ensure_default_mcp_entry_token 自动创建唯一全局默认令牌；删除唯一全局令牌必须返回 Conflict
    let (def_tok, _, created) = store.ensure_default_mcp_entry_token()?;
    assert!(created);
    assert!(matches!(
        store.delete_mcp_entry_token(&def_tok.id),
        Err(StoreError::Conflict(_))
    ));

    // 更新入口令牌元信息
    let (upd_tok, _) = store.update_mcp_entry_token(
        &def_tok.id,
        &McpEntryTokenUpsertRequest {
            name: String::from("Renamed Default"),
            agent: Some(String::from("claude")),
            client_kind: Some(String::from("claude")),
            color: Some(String::from("#22c55e")),
            machine_id: None,
        },
    )?;
    assert_eq!(upd_tok.name, "Renamed Default");

    // 建第二个全局令牌后允许删除第一个
    let (_, _) = store.create_mcp_entry_token(
        &McpEntryTokenUpsertRequest {
            name: String::from("Backup Global"),
            agent: None,
            client_kind: None,
            color: None,
            machine_id: None,
        },
        false,
    )?;
    store.delete_mcp_entry_token(&def_tok.id)?;

    // Upstreams / Projects / DeviceOverride / ToolOverrides / Secrets 完整删除路径
    store.upsert_mcp_upstream(&make_upstream("temp-up", Some("global")))?;
    store.delete_mcp_upstream("global", "temp-up")?;

    store.upsert_mcp_project(&McpProject {
        id: String::from("temp-proj"),
        name: String::from("Temp"),
        description: None,
        note: None,
        color: None,
        disabled_tools: Vec::new(),
        upstreams: Vec::new(),
        updated_at_ms: None,
    })?;
    store.delete_mcp_project("temp-proj")?;

    let default_ov = store.get_mcp_device_override("nonexistent-machine")?;
    assert_eq!(default_ov.machine_id, "nonexistent-machine");

    store.upsert_mcp_tool_override(&McpToolOverride {
        service_id: String::from("global/temp-up"),
        original_tool_name: String::from("run"),
        scope_type: McpOverrideScope::Default,
        scope_id: None,
        alias_suffix: Some(String::from("go")),
        description: None,
        updated_at_ms: 0,
    })?;
    store.delete_mcp_tool_override("global/temp-up", "run", "default", None)?;

    store.upsert_mcp_secret(MCP_SCOPE_GLOBAL, "TEMP_KEY", None, "temp-val")?;
    store.delete_mcp_secret(MCP_SCOPE_GLOBAL, "TEMP_KEY")?;
    assert!(store.list_mcp_secrets(Some(MCP_SCOPE_GLOBAL))?.is_empty());
    Ok(())
}

#[test]
fn skills_full_crud_batch_assignments_and_bundle_refs() -> TestResult {
    let store = SqliteStore::open_in_memory()?.with_secret_key("skills-crud-key")?;
    let payload = b"bundle-for-ref-check";
    let sha = hex::encode(Sha256::digest(payload));

    let mut rec = make_skill_record("sk-ref", "ref-skill", SkillScope::Global);
    rec.bundle_sha256 = Some(sha.clone());
    store.upsert_skill_record(&rec)?;
    assert_eq!(store.list_skill_records()?.len(), 1);
    assert!(store.list_referenced_skill_bundle_shas()?.contains(&sha));

    // batch_upsert_skill_assignments + clear_machine_overrides
    let v_batch = store.batch_upsert_skill_assignments(
        &[
            SkillAssignment {
                id: None,
                skill_id: String::from("sk-ref"),
                machine_id: None,
                client_id: String::from("claude"),
                target_key: None,
                scope: SkillScope::Global,
                project_id: None,
                enabled: true,
                deploy_mode: None,
                clear_machine_overrides: false,
                updated_at_ms: None,
            },
            SkillAssignment {
                id: None,
                skill_id: String::from("sk-ref"),
                machine_id: Some(String::from("m-a")),
                client_id: String::from("codex"),
                target_key: None,
                scope: SkillScope::Global,
                project_id: None,
                enabled: true,
                deploy_mode: None,
                clear_machine_overrides: false,
                updated_at_ms: None,
            },
        ],
        false,
    )?;
    assert!(v_batch >= store.get_skill_config_version()?);
    assert_eq!(store.list_skill_assignments()?.len(), 2);

    // 按 key 删除 machine 级分配，再按 id 删除 global 级分配
    store.delete_skill_assignment_by_key("sk-ref", Some("m-a"), "codex", None, "global", None)?;
    let remaining = store.list_skill_assignments()?;
    assert_eq!(remaining.len(), 1);
    let rem_id = remaining
        .first()
        .and_then(|a| a.id.clone())
        .ok_or("assignment id missing")?;
    store.delete_skill_assignment(&rem_id)?;
    assert!(store.list_skill_assignments()?.is_empty());

    // Source CRUD + Snapshot + Settings + Machine Status
    let now = now_timestamp_ms();
    store.upsert_skill_source(
        &SkillSource {
            id: String::from("src-1"),
            name: String::from("My Source"),
            kind: SkillSourceKind::Git,
            repo_url: String::from("https://github.com/org/skills.git"),
            default_branch: None,
            subpath: None,
            secret_name: None,
            auth_type: SkillSourceAuthType::None,
            allow_private_net: false,
            fetcher_machine_id: None,
            enabled: true,
            description: None,
            last_synced_at_ms: None,
            last_error: None,
            created_at_ms: now,
            updated_at_ms: now,
        },
        None,
    )?;
    assert_eq!(store.list_skill_sources()?.len(), 1);
    assert_eq!(store.get_skill_source("src-1")?.name, "My Source");
    let snap = store.get_skill_config_snapshot()?;
    assert_eq!(snap.skills.len(), 1);
    assert_eq!(store.get_skill_settings()?.config_version, snap.version);
    store.delete_skill_source("src-1")?;
    store.delete_skill_record("sk-ref")?;
    assert!(store.list_skill_records()?.is_empty());

    assert!(matches!(
        store.get_skill_machine_status("missing-machine"),
        Err(StoreError::MachineNotFound(_))
    ));
    Ok(())
}
