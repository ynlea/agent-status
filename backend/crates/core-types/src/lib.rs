//! 轻芽 v2 核心领域模型、标准错误契约与 `OpenAPI` / `WebSocket` 数据传输结构。
//!
//! 遵循单一路径导出约定，各子模块按职责边界清晰划分，不使用通配符重导出。

pub mod command;
pub mod common;
pub mod error;
pub mod local;
pub mod mcp;
pub mod quota;
pub mod session;
pub mod skill;
pub mod usage;
pub mod ws;

#[cfg(test)]
mod tests {
    use crate::common::{
        redact_email, sanitize_agent_slug, short_summary, ALL_CODING_AGENTS, ALL_QUOTA_AGENTS,
    };
    use crate::error::{ApiErrorCode, ErrorBody};
    use crate::mcp::{format_mcp_service_id, is_valid_mcp_slug, parse_mcp_service_id};
    use crate::session::{MarkerEntry, SessionState, StateConfidence};
    use crate::skill::is_valid_skill_slug;
    use crate::usage::UsageMetrics;
    use crate::ws::{MachineDeletedPayload, WsEnvelope, WsEvent};

    #[test]
    fn session_state_priority_ordering_is_strict() {
        assert!(SessionState::Confirm > SessionState::Working);
        assert!(SessionState::Working > SessionState::Done);
        assert!(SessionState::Done > SessionState::Idle);
        assert_eq!(SessionState::Confirm.priority(), 4);
        assert_eq!(SessionState::Working.priority(), 3);
        assert_eq!(SessionState::Done.priority(), 2);
        assert_eq!(SessionState::Idle.priority(), 1);
        assert_eq!(SessionState::Confirm.color(), "red");
        assert_eq!(SessionState::Idle.color(), "empty");
    }

    #[test]
    fn canonical_agent_registries_have_exact_counts() {
        assert_eq!(ALL_CODING_AGENTS.len(), 26);
        assert_eq!(ALL_QUOTA_AGENTS.len(), 15);
    }

    #[test]
    fn error_body_matches_v2_json_contract() -> Result<(), serde_json::Error> {
        let err = ErrorBody::new(ApiErrorCode::Unauthorized, "invalid or missing key");
        let val = serde_json::to_value(&err)?;
        assert_eq!(
            val,
            serde_json::json!({
                "error": {
                    "code": "unauthorized",
                    "message": "invalid or missing key"
                }
            })
        );
        assert_eq!(ApiErrorCode::Unauthorized.http_status(), 401);
        Ok(())
    }

    #[test]
    fn usage_metrics_five_part_derived_fields() {
        let mut m = UsageMetrics {
            input_tokens: 1_000,
            output_tokens: 500,
            reasoning_tokens: 300,
            cache_write_tokens: 1_000,
            cache_read_tokens: 2_000,
            ..UsageMetrics::default()
        };
        m.fill_derived();
        assert_eq!(m.real_usage, 4_500);
        assert_eq!(m.cache_hit_rate, Some(0.5));
    }

    #[test]
    fn marker_entry_accepts_both_rfc3339_and_epoch_ms() -> Result<(), serde_json::Error> {
        let plugin_json = r#"{
            "agent": "opencode",
            "session_id": "sess-1",
            "state": "working",
            "confidence": "exact",
            "updated_at": "2026-12-14T13:39:50.250Z"
        }"#;
        let parsed: MarkerEntry = serde_json::from_str(plugin_json)?;
        assert_eq!(parsed.state, SessionState::Working);
        assert_eq!(parsed.confidence, StateConfidence::Exact);
        let serialized = serde_json::to_string(&parsed)?;
        assert!(serialized.contains("2026-12-14T13:39:50.250Z"));

        let epoch_json = r#"{
            "agent": "claude",
            "session_id": "sess-2",
            "state": "confirm",
            "updated_at": 1765719590250
        }"#;
        let parsed_epoch: MarkerEntry = serde_json::from_str(epoch_json)?;
        assert_eq!(parsed_epoch.state, SessionState::Confirm);
        assert_eq!(parsed_epoch.updated_at, 1_765_719_590_250);
        Ok(())
    }

    #[test]
    fn slug_and_privacy_helpers_enforce_invariants() {
        assert!(is_valid_skill_slug("code-review"));
        assert!(!is_valid_skill_slug("../escape"));
        assert!(!is_valid_skill_slug("synced"));

        assert!(is_valid_mcp_slug("fast-context"));
        assert!(!is_valid_mcp_slug("global"));
        assert_eq!(format_mcp_service_id("", "codegraph"), "global/codegraph");
        assert_eq!(
            parse_mcp_service_id("proj-a/codegraph"),
            Some(("proj-a", "codegraph"))
        );

        assert_eq!(sanitize_agent_slug("  Claude/Code! "), "claudecode");
        assert_eq!(redact_email("alice@example.com"), "al***@example.com");
        assert_eq!(
            short_summary("  first   line\nsecond line", 20),
            "first line"
        );
    }

    #[test]
    fn ws_envelope_flattens_type_and_payload() -> Result<(), serde_json::Error> {
        let env = WsEnvelope {
            seq: Some(7),
            at_ms: 1_765_719_590_000,
            event: WsEvent::MachineDeleted(MachineDeletedPayload {
                machine_id: String::from("dev-box"),
                at_ms: 1_765_719_590_000,
            }),
        };
        let raw = serde_json::to_value(&env)?;
        assert_eq!(
            raw.get("type").and_then(serde_json::Value::as_str),
            Some("machine_deleted")
        );
        assert_eq!(
            raw.get("payload")
                .and_then(|p| p.get("machine_id"))
                .and_then(serde_json::Value::as_str),
            Some("dev-box")
        );
        Ok(())
    }
}
