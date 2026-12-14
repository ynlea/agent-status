//! 纯同步 `<3ms` `qingya statusline` 状态栏被动额度推送直写引擎（支持 Claude Code 与 Antigravity）。

use std::path::Path;

use core_types::common::{sanitize_agent_slug, TimestampMs};
use core_types::quota::{QuotaWindowKind, StatuslinePushPayload};
use serde_json::{Map, Value};

use crate::quota_common::{
    classify_antigravity_bucket_id, float_val_ok, infer_antigravity_group,
    make_bucket_from_remaining, make_bucket_from_used, parse_flex_time_ms, resolve_quota_account,
    write_statusline_push,
};
use crate::usage_common::first_str;

/// 解析标准输入 JSON（上限 512 KiB）并原子落盘至 `<push_dir>/<agent>.json`。
pub fn process_statusline_bytes(
    agent_hint: &str,
    push_dir: &Path,
    stdin_bytes: &[u8],
    now_ms: TimestampMs,
) -> Option<StatuslinePushPayload> {
    if stdin_bytes.is_empty() {
        return None;
    }
    let parsed: Value = serde_json::from_slice(stdin_bytes).ok()?;
    let raw = parsed.as_object()?;

    let mut slug = sanitize_agent_slug(agent_hint);
    if slug == "unknown" {
        let is_ag = raw
            .get("product")
            .and_then(Value::as_str)
            .is_some_and(|p| p.eq_ignore_ascii_case("antigravity"))
            || raw.get("quota").is_some_and(Value::is_object);
        if is_ag {
            slug = String::from("antigravity");
        } else if raw.get("rate_limits").is_some_and(Value::is_object) {
            slug = String::from("claude");
        } else {
            return None;
        }
    }

    let payload = match slug.as_str() {
        "claude" => parse_claude_statusline(raw, now_ms)?,
        "antigravity" => parse_antigravity_statusline(raw, now_ms)?,
        _ => return None,
    };

    if write_statusline_push(push_dir, &payload).is_err() {
        return None;
    }
    Some(payload)
}

fn parse_claude_statusline(
    raw: &Map<String, Value>,
    now_ms: TimestampMs,
) -> Option<StatuslinePushPayload> {
    let rl = raw.get("rate_limits").and_then(Value::as_object)?;
    let mut buckets = Vec::with_capacity(2);

    if let Some(fh) = rl.get("five_hour").and_then(Value::as_object) {
        if let Some(used) = float_val_ok(fh, "used_percentage") {
            let resets = fh.get("resets_at").and_then(parse_flex_time_ms);
            buckets.push(make_bucket_from_used(
                "five_hour",
                None,
                "5h Limit",
                QuotaWindowKind::FiveHours,
                300,
                used,
                resets,
                None,
            ));
        }
    }
    if let Some(sd) = rl.get("seven_day").and_then(Value::as_object) {
        if let Some(used) = float_val_ok(sd, "used_percentage") {
            let resets = sd.get("resets_at").and_then(parse_flex_time_ms);
            buckets.push(make_bucket_from_used(
                "seven_day",
                None,
                "Weekly Limit",
                QuotaWindowKind::Weekly,
                10080,
                used,
                resets,
                None,
            ));
        }
    }
    if buckets.is_empty() {
        return None;
    }

    let email = first_str(raw, &["email"])
        .or_else(|| {
            raw.get("account")
                .and_then(Value::as_object)
                .and_then(|a| first_str(a, &["email", "emailAddress"]))
        })
        .or_else(|| {
            raw.get("user")
                .and_then(Value::as_object)
                .and_then(|u| first_str(u, &["email"]))
        })
        .unwrap_or_default();
    let (acc_key, acc_label) = resolve_quota_account("claude", &email, "", "", "");

    Some(StatuslinePushPayload {
        agent: String::from("claude"),
        account_key: Some(acc_key),
        account_label: (!acc_label.is_empty()).then_some(acc_label),
        plan_tier: None,
        buckets,
        captured_at: now_ms,
    })
}

fn parse_antigravity_statusline(
    raw: &Map<String, Value>,
    now_ms: TimestampMs,
) -> Option<StatuslinePushPayload> {
    let email = first_str(raw, &["email"]).unwrap_or_default();
    let plan_tier = first_str(raw, &["plan_tier"]).unwrap_or_default();
    let mut buckets = Vec::new();

    if let Some(qmap) = raw.get("quota").and_then(Value::as_object) {
        let mut keys: Vec<&String> = qmap.keys().collect();
        keys.sort();
        for id in keys {
            let Some(bm) = qmap.get(id).and_then(Value::as_object) else {
                continue;
            };
            if bm.get("disabled").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            let Some(frac) = float_val_ok(bm, "remaining_fraction") else {
                continue;
            };
            let resets = bm
                .get("reset_time")
                .and_then(parse_flex_time_ms)
                .or_else(|| {
                    float_val_ok(bm, "reset_in_seconds")
                        .filter(|s| *s > 0.0)
                        .map(|s| now_ms.saturating_add((s * 1000.0) as i64))
                });
            let (win, mins, label) = classify_antigravity_bucket_id(id, "");
            let group = infer_antigravity_group(id);
            let mut bucket = make_bucket_from_remaining(
                id,
                group,
                label,
                win,
                mins,
                frac * 100.0,
                resets,
                None,
            );
            // 状态栏按桶粒度判定闲置：剩余接近 100% 且无有效重置时间时标记 idle。
            if frac >= 0.9999 && resets.is_none() {
                bucket.idle = true;
            }
            buckets.push(bucket);
        }
    }

    if buckets.is_empty() && email.is_empty() && plan_tier.is_empty() {
        return None;
    }

    let (acc_key, acc_label) = resolve_quota_account("antigravity", &email, "", "", "");
    Some(StatuslinePushPayload {
        agent: String::from("antigravity"),
        account_key: Some(acc_key),
        account_label: (!acc_label.is_empty()).then_some(acc_label),
        plan_tier: (!plan_tier.is_empty()).then_some(plan_tier),
        buckets,
        captured_at: now_ms,
    })
}

#[cfg(test)]
mod tests {
    use super::process_statusline_bytes;
    use crate::quota_common::read_statusline_push;

    #[test]
    fn statusline_auto_detects_claude_and_antigravity() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let now_ms = 1_765_700_000_000;

        let claude_json = br#"{"email":"alice@example.com","rate_limits":{"five_hour":{"used_percentage":35.5,"resets_at":"2026-12-15T10:00:00Z"},"seven_day":{"used_percentage":12.0}}}"#;
        let cl = process_statusline_bytes("", dir.path(), claude_json, now_ms)
            .ok_or("missing claude push")?;
        assert_eq!(cl.agent, "claude");
        assert_eq!(cl.buckets.len(), 2);
        assert_eq!(cl.account_label.as_deref(), Some("al***@example.com"));
        assert!(read_statusline_push(dir.path(), "claude").is_some());

        let ag_json = br#"{"product":"antigravity","email":"Alice@Example.com","plan_tier":"pro","quota":{"gemini-5h":{"remaining_fraction":0.8,"reset_time":"2026-12-15T12:00:00Z"},"3p-weekly":{"remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"},"disabled-b":{"disabled":true,"remaining_fraction":0.5}}}"#;
        let ag = process_statusline_bytes("", dir.path(), ag_json, now_ms)
            .ok_or("missing ag push")?;
        assert_eq!(ag.agent, "antigravity");
        assert_eq!(ag.buckets.len(), 2);
        let idle_b = ag
            .buckets
            .iter()
            .find(|b| b.id == "3p-weekly")
            .ok_or("missing 3p-weekly")?;
        assert!(idle_b.idle);
        assert_eq!(ag.account_key, cl.account_key);
        Ok(())
    }
}
