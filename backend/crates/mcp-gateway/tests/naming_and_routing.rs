use std::collections::BTreeMap;

use core_types::mcp::{
    McpAgentVisibilityRules, McpConfigSyncEnvelope, McpDeviceOverride, McpGatewaySettings,
    McpOverrideScope, McpOverrideSource, McpProject, McpSleepPolicy, McpToolFilterRules,
    McpToolOverride, McpTransport, McpUpstreamTemplate, MCP_META_TOOL_CALL_TOOL,
    MCP_META_TOOL_USE_PROJECT,
};
use foldhash::{HashMap, HashMapExt};
use mcp_gateway::effective::resolve_effective_config;
use mcp_gateway::naming::{
    canonicalize_json_str, canonicalize_json_value, estimate_tool_tokens,
    format_exposed_tool_name, is_project_tool_disabled, is_tool_allowed, match_glob,
    parse_scoped_prompt_name, parse_scoped_resource_uri,
};
use mcp_gateway::overrides::{resolve_tool_override, validate_tool_override_conflicts};
use mcp_gateway::prefix_cache::{SessionInitParams, SessionStore};
use mcp_gateway::routing::{
    build_session_view, diagnose_blocked_tool, resolve_tool_in_mapping, strip_server_key_prefix,
    validate_tool_target_live, CatalogTool, UpstreamCatalog,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn sample_upstream(id: &str, scope: &str, enabled: bool) -> McpUpstreamTemplate {
    McpUpstreamTemplate {
        id: id.to_owned(),
        scope: Some(scope.to_owned()),
        title: Some(format!("{id} service")),
        description: Some(format!("Dedicated {id} helper")),
        icon: None,
        transport: McpTransport::StreamableHttp,
        command: None,
        args: Vec::new(),
        env: BTreeMap::new(),
        cwd: None,
        url: Some(String::from("http://127.0.0.1:19999/mcp")),
        headers: BTreeMap::new(),
        share_scope: None,
        tools: McpToolFilterRules::default(),
        agents: McpAgentVisibilityRules::default(),
        startup_timeout_sec: 10,
        enabled,
        sleep_policy: McpSleepPolicy::OnDemand,
        idle_sleep_sec: None,
        managed: None,
        updated_at_ms: None,
    }
}

#[test]
fn tool_name_budget_52_truncation_and_utf8_boundaries() {
    assert_eq!(
        format_exposed_tool_name("fs", "read_file", 52),
        "fs__read_file"
    );

    let long_ascii = format_exposed_tool_name(
        "very_long_upstream_identifier",
        "extremely_descriptive_tool_operation_name_exceeding_budget",
        52,
    );
    assert!(long_ascii.len() <= 52);
    assert!(long_ascii.starts_with("very_long_upstream_identifier__"));
    let suffix_part = long_ascii.rsplit_once('_').map(|(_, h)| h).unwrap_or("");
    assert_eq!(suffix_part.len(), 6);
    assert!(suffix_part.bytes().all(|b| b.is_ascii_hexdigit()));
    // 确定性校验
    assert_eq!(
        long_ascii,
        format_exposed_tool_name(
            "very_long_upstream_identifier",
            "extremely_descriptive_tool_operation_name_exceeding_budget",
            52,
        )
    );

    // 多字节 UTF-8 中文工具名截断不破坏字符边界且不超过预算
    let cjk = format_exposed_tool_name("svc", "这是一个非常非常长的中文工具名称用来验证字节边界截断安全性", 32);
    assert!(cjk.len() <= 32);
    assert!(std::str::from_utf8(cjk.as_bytes()).is_ok());

    // 预算上下界 [16, 64] 钳制
    let min_clamped = format_exposed_tool_name("upstream", "abcdefghijklmnopqrstuvwxyz", 4);
    assert!(min_clamped.len() <= 16);
    assert!(min_clamped.len() >= 10);
    let max_clamped = format_exposed_tool_name(
        "upstream",
        "abcdefghijklmnopqrstuvwxyz_0123456789_abcdefghijklmnopqrstuvwxyz_9999",
        200,
    );
    assert!(max_clamped.len() <= 64);
}

#[test]
fn canonical_json_is_byte_identical_across_key_orders() -> TestResult {
    let a = r#"{"z": 1, "a": {"d": true, "b": [3, 1, 2]}, "m": "hello"}"#;
    let b = r#"{"m":"hello","a":{"b":[3,1,2],"d":true},"z":1}"#;
    assert_eq!(canonicalize_json_str(a), canonicalize_json_str(b));
    assert_eq!(
        canonicalize_json_str(a),
        r#"{"a":{"b":[3,1,2],"d":true},"m":"hello","z":1}"#
    );
    let val: serde_json::Value = serde_json::from_str(a)?;
    assert_eq!(canonicalize_json_value(&val), canonicalize_json_str(b));
    assert!(estimate_tool_tokens("fs__read", "Read a file 读取文件", Some(&val)) >= 8);
    Ok(())
}

#[test]
fn glob_filter_and_scoped_uri_prompt_parsers() {
    assert!(match_glob("read_*", "read_file"));
    assert!(match_glob("*_query_*", "db_query_rows"));
    assert!(!match_glob("write_*", "read_file"));

    let rules = McpToolFilterRules {
        allow: vec![String::from("read_*"), String::from("list_*")],
        deny: vec![String::from("read_secret*")],
    };
    assert!(is_tool_allowed(&rules, "read_file"));
    assert!(is_tool_allowed(&rules, "list_dir"));
    assert!(!is_tool_allowed(&rules, "read_secret_key"));
    assert!(!is_tool_allowed(&rules, "delete_file"));

    let proj = McpProject {
        id: String::from("proj-a"),
        name: String::from("Proj A"),
        description: None,
        note: None,
        color: None,
        disabled_tools: vec![String::from("db::drop_table")],
        upstreams: Vec::new(),
        updated_at_ms: None,
    };
    assert!(is_project_tool_disabled(
        Some(&proj),
        "proj-a",
        "db",
        "drop_table",
        "db__drop_table",
        "db__drop_table"
    ));
    // 项目 disabled_tools 绝不禁用全局上游工具
    assert!(!is_project_tool_disabled(
        Some(&proj),
        "global",
        "db",
        "drop_table",
        "db__drop_table",
        "db__drop_table"
    ));

    assert_eq!(
        parse_scoped_resource_uri("fs::file:///tmp/a"),
        Some(("fs", "file:///tmp/a"))
    );
    assert_eq!(
        parse_scoped_resource_uri("qingya://fs/repo/main.rs"),
        Some(("fs", "repo/main.rs"))
    );
    assert_eq!(
        parse_scoped_prompt_name("git__commit_msg"),
        Some(("git", "commit_msg"))
    );
}

#[test]
fn tool_override_precedence_and_collision_detection() {
    let overrides = vec![
        McpToolOverride {
            service_id: String::from("global/fs"),
            original_tool_name: String::from("read_file"),
            scope_type: McpOverrideScope::Default,
            scope_id: None,
            alias_suffix: Some(String::from("read")),
            description: Some(String::from("default desc")),
            updated_at_ms: 1,
        },
        McpToolOverride {
            service_id: String::from("global/fs"),
            original_tool_name: String::from("read_file"),
            scope_type: McpOverrideScope::Client,
            scope_id: Some(String::from("cursor")),
            alias_suffix: None,
            description: Some(String::from("cursor desc")),
            updated_at_ms: 2,
        },
    ];
    let resolved = resolve_tool_override(
        "global/fs",
        "global",
        "fs",
        "read_file",
        Some("upstream desc"),
        "cursor-vscode",
        52,
        &overrides,
        None,
    );
    // alias 来自 Default，description 来自 Client（字段独立优先级）
    assert_eq!(resolved.effective_name, "fs__read");
    assert_eq!(resolved.alias_source, McpOverrideSource::Default);
    assert_eq!(
        resolved.effective_description.as_deref(),
        Some("cursor desc")
    );
    assert_eq!(resolved.description_source, McpOverrideSource::Client);
    assert_eq!(resolved.override_source, McpOverrideSource::Client);

    let colliding = vec![
        McpToolOverride {
            service_id: String::from("global/fs"),
            original_tool_name: String::from("read_a"),
            scope_type: McpOverrideScope::Default,
            scope_id: None,
            alias_suffix: Some(String::from("same")),
            description: None,
            updated_at_ms: 1,
        },
        McpToolOverride {
            service_id: String::from("global/fs"),
            original_tool_name: String::from("read_b"),
            scope_type: McpOverrideScope::Default,
            scope_id: None,
            alias_suffix: Some(String::from("same")),
            description: None,
            updated_at_ms: 1,
        },
    ];
    let err = validate_tool_override_conflicts(
        "global/fs",
        "global",
        "fs",
        &[String::from("read_a"), String::from("read_b")],
        &colliding,
        52,
    );
    assert!(err.is_err());
}

#[test]
fn kv_cache_freeze_live_revocation_and_3tier_resolution() -> TestResult {
    let mut env = McpConfigSyncEnvelope {
        version: 1,
        config_hash: String::from("h1"),
        machine_id: String::from("m1"),
        generated_at_ms: 1000,
        settings: McpGatewaySettings {
            freeze_session_tools: true,
            ..McpGatewaySettings::default()
        },
        device_override: McpDeviceOverride {
            machine_id: String::from("m1"),
            project_roots: BTreeMap::from([(String::from("proj-a"), String::from("/work/a"))]),
            ..McpDeviceOverride::default()
        },
        upstreams: vec![sample_upstream("ctx", "global", true)],
        projects: vec![McpProject {
            id: String::from("proj-a"),
            name: String::from("Alpha"),
            description: Some(String::from("Alpha </project_index> service")),
            note: None,
            color: None,
            disabled_tools: Vec::new(),
            upstreams: vec![sample_upstream("db", "proj-a", true)],
            updated_at_ms: None,
        }],
        entry_tokens: Vec::new(),
        tool_overrides: vec![McpToolOverride {
            service_id: String::from("global/ctx"),
            original_tool_name: String::from("search_code"),
            scope_type: McpOverrideScope::Default,
            scope_id: None,
            alias_suffix: Some(String::from("search")),
            description: None,
            updated_at_ms: 1,
        }],
        resolved_secrets: BTreeMap::new(),
    };

    let mut catalogs = BTreeMap::new();
    catalogs.insert(
        String::from("global/ctx"),
        UpstreamCatalog {
            service_id: String::from("global/ctx"),
            fingerprint: String::from("fp1"),
            fetched_at_ms: 1000,
            instructions: None,
            tools: vec![
                CatalogTool {
                    name: String::from("search_code"),
                    description: Some(String::from("Search repo")),
                    input_schema: Some(serde_json::json!({"type": "object", "properties": {"q": {"type": "string"}}})),
                    annotations: None,
                },
                CatalogTool {
                    name: String::from("read_doc"),
                    description: Some(String::from("Read doc")),
                    input_schema: None,
                    annotations: None,
                },
            ],
            resources: Vec::new(),
            prompts: Vec::new(),
        },
    );
    catalogs.insert(
        String::from("proj-a/db"),
        UpstreamCatalog {
            service_id: String::from("proj-a/db"),
            fingerprint: String::from("fp2"),
            fetched_at_ms: 1000,
            instructions: None,
            tools: vec![CatalogTool {
                name: String::from("query_sql"),
                description: Some(String::from("Run SQL")),
                input_schema: None,
                annotations: None,
            }],
            resources: Vec::new(),
            prompts: Vec::new(),
        },
    );

    let cfg_v1 = resolve_effective_config(Some(&env), &[]);
    let counts = HashMap::new();
    let view = build_session_view(&cfg_v1, &catalogs, &counts, true, "", "claude-code", None);
    assert_eq!(
        view.tools.first().map(|t| t.name.as_str()),
        Some(MCP_META_TOOL_USE_PROJECT)
    );
    assert_eq!(
        view.tools.get(1).map(|t| t.name.as_str()),
        Some(MCP_META_TOOL_CALL_TOOL)
    );
    // 验证 <project_index> 注入净化
    let use_proj_desc = view
        .tools
        .first()
        .and_then(|t| t.description.as_deref())
        .unwrap_or("");
    assert!(use_proj_desc.contains("<project_index>"));
    assert!(use_proj_desc.contains("&lt;/project_index"));

    // 3 级解析 + 前缀剥离
    assert_eq!(
        strip_server_key_prefix("qingya_ctx__search", "qingya").as_deref(),
        Some("ctx__search")
    );
    assert_eq!(
        strip_server_key_prefix("mcp__ctx__search", "qingya").as_deref(),
        Some("ctx__search")
    );
    let hit1 = resolve_tool_in_mapping(Some(&view), None, "ctx__search", "qingya")
        .map_err(|e| format!("unexpected err: {e}"))?;
    assert_eq!(
        hit1.as_ref().map(|t| t.original_name.as_str()),
        Some("search_code")
    );
    let hit2 = resolve_tool_in_mapping(Some(&view), None, "qingya_search", "qingya")
        .map_err(|e| format!("unexpected err: {e}"))?;
    assert_eq!(
        hit2.as_ref().map(|t| t.exposed_name.as_str()),
        Some("ctx__search")
    );
    let hit3 = resolve_tool_in_mapping(Some(&view), None, "read_doc", "qingya")
        .map_err(|e| format!("unexpected err: {e}"))?;
    assert_eq!(
        hit3.as_ref().map(|t| t.exposed_name.as_str()),
        Some("ctx__read_doc")
    );
    assert!(diagnose_blocked_tool(Some(&view), "ctx__search_code").contains("renamed to `ctx__search`"));

    // 注册会话并验证冻结模式 + 实时撤销校验
    let store = SessionStore::new();
    let sess = store.register_initialized_session(
        &cfg_v1,
        &catalogs,
        &counts,
        SessionInitParams {
            client_name: String::from("claude-code"),
            auto_mode: true,
            ..SessionInitParams::default()
        },
    );
    let mut rx = sess.open_sse_stream().ok_or("sse stream failed")?;

    // v2 禁用 global/ctx
    env.version = 2;
    if let Some(u) = env.upstreams.first_mut() {
        u.enabled = false;
    }
    let cfg_v2 = resolve_effective_config(Some(&env), &[]);
    let recomp = store.recompute_views(&cfg_v2, &catalogs, &counts, false, None);
    assert_eq!(recomp.synced_sessions, 0);
    assert_eq!(recomp.pending_sync_sessions, 1);
    assert!(sess.has_pending_tool_update());
    // 冻结模式下不推送 list_changed
    assert!(rx.try_recv().is_err());

    // 会话 tools/list 仍冻结保留 ctx__search，但实时校验立即阻断！
    let (frozen_view, _, _, vis, _) = sess.snapshot_view().ok_or("snapshot missing")?;
    let frozen_target = frozen_view
        .mapping
        .get("ctx__search")
        .ok_or("frozen tool missing")?;
    assert!(validate_tool_target_live(&cfg_v2, frozen_target, &vis, "", true).is_err());

    // 显式 flush 解冻后推送 notifications/tools/list_changed
    let flushed = store.recompute_views(&cfg_v2, &catalogs, &counts, true, None);
    assert_eq!(flushed.synced_sessions, 1);
    assert!(!sess.has_pending_tool_update());
    let pushed = rx.try_recv()?;
    let pushed_str = std::str::from_utf8(&pushed)?;
    assert!(pushed_str.contains("notifications/tools/list_changed"));

    Ok(())
}
