# Agent Status API Contract (v1)

Frozen for first integration of monitor, server, and mobile client. Mock implementation: `cmd/mock`.

## Auth

All `/api/v1/*` routes require a pre-shared key:

- Preferred: `Authorization: Bearer <key>`
- Alternative: `X-Agent-Status-Key: <key>`
- WebSocket (debug only): `?key=<key>` query also accepted

Wrong/missing key → `401` with:

```json
{ "error": { "code": "unauthorized", "message": "invalid or missing key" } }
```

## Session state

| Value | Color | Meaning |
|-------|-------|---------|
| `confirm` | red | Needs human on the host machine |
| `working` | yellow | Agent is busy |
| `done` | green | Just finished |
| `idle` | empty | No active work |

Priority when merging: `confirm` > `working` > `done` > `idle`.

Agents: canonical lowercase slugs across all 26 supported coding agents (`claude`, `codex`, `antigravity`, `gemini`, `copilot`, `opencode`, `pi`, `omp`, `omo`, `dsh`, `kimi`, `qwen`, `openclaw`, `hermes`, `cline`, `roo`, `kilo`, `amp`, `droid`, `goose`, `zed`, `kiro`, `grok`, `zcode`, `codebuddy`, `workbuddy`). Platforms: `linux` | `windows`.

## REST

### `POST /api/v1/report`

Monitor push of machine heartbeat + sessions snapshot.

```json
{
  "machine_id": "uuid-or-stable-id",
  "machine_name": "desk-linux",
  "platform": "linux",
  "reported_at": "2026-07-18T12:00:00Z",
  "sessions": [
    {
      "machine_id": "uuid-or-stable-id",
      "agent": "claude",
      "session_id": "sess-1",
      "display_name": "demo-project",
      "state": "confirm",
      "message": "waiting for approval",
      "updated_at": "2026-07-18T12:00:00Z"
    }
  ]
}
```

Response:

```json
{ "ok": true, "changed": 1 }
```

On **state change**, server emits WS `session_upsert` and `notification`.

### `POST /api/v1/usage/report`

Monitor batch upsert of token usage events (idempotent by `dedupe_key`, scoped with `machine_id` prefix server-side).

```json
{
  "machine_id": "uuid-or-stable-id",
  "machine_name": "desk-linux",
  "platform": "linux",
  "reported_at": "2026-07-19T12:00:00Z",
  "events": [
    {
      "dedupe_key": "claude:msg_01ABC",
      "agent": "claude",
      "model": "claude-sonnet-4-5",
      "session_id": "sess-1",
      "occurred_at": "2026-07-19T12:00:00Z",
      "input_tokens": 100,
      "output_tokens": 50,
      "reasoning_tokens": 0,
      "cache_write_tokens": 0,
      "cache_hit_tokens": 1000
    }
  ]
}
```

Notes:

- `agent`: canonical lowercase slug (`claude`, `codex`, `antigravity`, etc.; matches `^[a-z0-9][a-z0-9_-]{0,31}$`)
- Codex `input_tokens` must already be **billed** (`raw input - cached`)
- Zero-token empty events are ignored
- Batch size max 2000

Response:

```json
{ "ok": true, "accepted": 1, "duplicates": 0 }
```

### `GET /api/v1/usage/summary`

Query:

| param | meaning |
|-------|---------|
| `from` / `to` | RFC3339 window (default last 24h if both omitted) |
| `machine_id` | optional filter |
| `agent` | optional `claude` / `codex` |
| `model` | optional exact model string |

Response metrics: `input_tokens`, `output_tokens`, `reasoning_tokens`, `cache_write_tokens`, `cache_hit_tokens`, `real_usage`, `cache_hit_rate`, `estimated_cost_usd`, `cache_saved_usd`, `event_count`, `priced`, plus optional timing & speed fields (`avg_ttft_ms`, `p50_ttft_ms`, `p90_ttft_ms`, `ttft_count`, `avg_tps`, `peak_tps`, `tps_mode`, `tps_count`, `total_duration_ms`).

- `real_usage` = input + output + cache_write + cache_hit (volume, not invoice; aligns with cc-switch — reasoning is a separate counter)
- Codex subagent rollouts skip parent-replay token prefixes when the parent rollout is available
- `estimated_cost_usd` is an estimate from `model_prices` (local override + OpenRouter sync + bundled seed), not a vendor invoice

### `GET /api/v1/usage/breakdown`

Same filters as summary, plus `group_by=agent|model|machine|day` (default `model`).

```json
{
  "from": "...",
  "to": "...",
  "group_by": "model",
  "groups": [{ "key": "claude-sonnet-4-5", "input_tokens": 100, "real_usage": 1150 }]
}
```

### `GET /api/v1/machines`

```json
{
  "machines": [
    {
      "machine_id": "uuid-or-stable-id",
      "machine_name": "desk-linux",
      "platform": "linux",
      "online": true,
      "last_seen_at": "2026-07-18T12:00:00Z"
    }
  ]
}
```

### `GET /api/v1/machines/{id}/sessions`

```json
{
  "machine_id": "uuid-or-stable-id",
  "sessions": [ /* Session objects */ ]
}
```

### `GET /api/v1/history?limit=50`

Newest first. Entries record `from_state` → `to_state` transitions.

### `GET /healthz`

Unauthenticated liveness: plain `ok`.

## WebSocket

`GET /api/v1/ws` (same auth as REST). Server pushes JSON events:

```json
{ "type": "session_upsert", "payload": { /* Session */ } }
```

| type | payload |
|------|---------|
| `session_upsert` | Session |
| `session_remove` | Session identity fields (future) |
| `notification` | NotificationPayload (`state`, `color`, ids, optional `message`) |
| `machine_online` | Machine |
| `machine_offline` | Machine |
| `machine_deleted` | `{ "machine_id", "at" }` |
| `usage_updated` | `{ "machine_id", "agents", "accepted", "at" }` |
| `quota_updated` | `{ "machine_id", "agents", "count", "at" }` |
| `command_updated` | MachineCommand (`id`, `machine_id`, `type`, `status`, `stage`, `stage_message`, `progress`, `error_message`, `result_json`, timestamps) — emitted on enqueue, pull, progress, online confirmation, completion, and timeout |
| `skill_config_updated` | `{ "version", "machine_id", "reason", "at" }` — pushed to App (`/api/v1/ws`) and Monitor (`/api/v1/monitor/ws`) whenever skill settings, records, assignments, or sources change |
| `skill_status_updated` | `{ "machine_id", "status": SkillMachineStatus, "at" }` — pushed to App when a monitor reports updated local skill deployment or conflict state |
| `error` | `{ "code", "message" }` |

`notification.color`: `red` | `yellow` | `green` | `empty`.

## Privacy

Allowed fields only: ids, agent type, display name, state, short message, timestamps.  
**Do not** put conversation text or full prompts in any field or log.

`message` is preferably a **short task summary** from the latest user prompt (first line, ~48 runes).  
When no summary is available it may be a short status label (`permission request`, etc.).

## Mock server

```bash
export PATH="$HOME/.local/go/bin:$PATH"
go run ./cmd/mock -addr :8080 -key dev-secret
```

Env: `AGENT_STATUS_ADDR`, `AGENT_STATUS_KEY`.

### Example curl

```bash
KEY=dev-secret
BASE=http://127.0.0.1:8080

# report
curl -sS -X POST "$BASE/api/v1/report" \
  -H "Authorization: Bearer $KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "machine_id": "m1",
    "machine_name": "desk-linux",
    "platform": "linux",
    "reported_at": "2026-07-18T12:00:00Z",
    "sessions": [{
      "agent": "claude",
      "session_id": "s1",
      "display_name": "demo",
      "state": "confirm",
      "updated_at": "2026-07-18T12:00:00Z"
    }]
  }'

# query
curl -sS -H "Authorization: Bearer $KEY" "$BASE/api/v1/machines"
curl -sS -H "Authorization: Bearer $KEY" "$BASE/api/v1/machines/m1/sessions"
curl -sS -H "Authorization: Bearer $KEY" "$BASE/api/v1/history?limit=10"
```

### Example websocat / wscat

```bash
# websocat
websocat "ws://127.0.0.1:8080/api/v1/ws" \
  -H="Authorization: Bearer dev-secret"
```

Then POST a report in another terminal; expect `session_upsert` and `notification` with `"color":"red"`.

## Shared Go types

`pkg/apitypes` — importable by mock, real server, and monitor.

## Remote Command Channel (v1)

Pre-shared key required on all routes. Used for monitor remote management commands (`app: "monitor"`).

### Monitor

- `GET /api/v1/monitor/ws?machine_id=...` — long-lived command channel (Bearer key). Server pushes `{type:"command_available"}` on enqueue; monitor should `commands/pull` immediately. Reconnect drains backlog.
- `POST /api/v1/commands/pull` — lease pending commands for `machine_id` (serial running).
- `POST /api/v1/commands/{id}/progress` — report intermediate remote-command / upgrade progress and renew lease. Body: `{ "machine_id", "stage", "stage_message", "progress", "extend_sec", "result_json" }`. Allowed `stage`: `queued` | `downloading` | `verifying` | `restarting` | `awaiting_online` | `fetching` | `auditing` | `unpacking` | `syncing`; `progress` clamped to `0..100`, `extend_sec` clamped to `30..180`. Broadcasts WS `command_updated`.
- `POST /api/v1/commands/{id}/result` — report terminal status (`succeeded` | `failed` | `rolled_back`) with optional `stage`, `stage_message`, `error_message`, `result_json`. For `self_update` with `restart_scheduled=true`, transitions to `running` + `awaiting_online` until the upgraded binary heartbeats via `POST /api/v1/report`.

### App

- `POST /api/v1/machines/{id}/commands` — enqueue monitor remote management command (`get_usage_config` / `update_usage_config` / `rescan_usage` / `get_status_config` / `setup_status_hooks` / `refresh_quota` / `get_quota_config` / `update_quota_config` / `self_update`). `payload.download_url`, when non-empty, must be a relative path strictly starting with `/api/v1/releases/download` (no scheme/host, `//`, `..`, or whitespace/control chars).
- `POST /api/v1/upgrades/batch` — create server-tracked `self_update` commands for multiple machines (max 100 targets). Body: `{ "targets": [{ "machine_id", "target_version", "download_url", "sha256" }], "target_version": "..." }`. Validates every target's `download_url` allowlist upfront (returns `400` on invalid URL). Deduplicates machines that already have an active `self_update` (`skipped` + existing command in `commands`). Returns `{ "commands": [...], "skipped": [...] }` and broadcasts WS `command_updated`.
- `GET /api/v1/commands` — list active/recent persisted commands ordered newest-first for UI recovery. Query params: `machine_id`, `type`, `active_only` (`1|true`), `recent_sec` (clamped up to 365 days), `limit` (default 50, max 200). Returns `{ "commands": [...] }`.
- `GET /api/v1/commands/{id}` — poll command status (`queued|running|succeeded|failed|rolled_back|timed_out|cancelled`), `stage`, `stage_message`, `progress`, and `result_json`.

## Token Usage Statistics (v1)

- `POST /api/v1/usage/report` — batch upsert token usage events (max 2000 per request), optional `timing_patches` (update-only OTel timing enrichment that never inserts duplicate events), and optional `context_snapshots` (max 2000 per request; per-session semantic context-window token breakdown computed locally by the monitor without uploading raw conversation text, carrying `agent`, `session_id`, `model`, `context_used`, `context_limit`, optional `request_budget`, `source` (`exact|hybrid|estimated`), `updated_at`, and non-overlapping semantic buckets `tool_results`, `assistant_replies`, `subagent_notices`, `system_tools`, `user_rules`, `system_prompt`, `compaction_summary`, `skills`, `mcp_tools`, `user_messages`, `system_overhead`). Each event carries `dedupe_key`, canonical lowercase `agent` slug (`^[a-z0-9][a-z0-9_-]{0,31}$`), `model`, `session_id`, optional `parent_session_id` (subagent attribution for session rollup), optional `session_title`, optional `cwd` (project working directory; populates durable `session_projects` so usage-only agents support `group_by=project`), `occurred_at`, non-overlapping token buckets (`input_tokens`, `output_tokens`, `reasoning_tokens`, `cache_write_tokens`, `cache_hit_tokens`), optional `cache_write_1h_tokens` (1h TTL subset billed at 1h rate), optional `reported_cost_usd` (authoritative provider-reported USD cost taking precedence over table estimate), optional `duration_ms`, optional `ttft_ms`, optional `streaming_ms`, and optional `is_turn_start`. On `dedupe_key` conflict, zero-valued timing fields (`duration_ms`, `ttft_ms`, `streaming_ms`) are safely backfilled.
- `GET /api/v1/usage/summary` — aggregated token volume, USD cost & cache savings (`cache_saved_usd`), and response timing metrics (`avg_ttft_ms`, `p50_ttft_ms`, `p90_ttft_ms`, `ttft_count`, `avg_tps`, `peak_tps`, `tps_mode`, `tps_count`, `total_duration_ms`). Applies provider-reported cost priority, 5m vs 1h cache-write pricing, and `>128k` / `>200k` long-context tiered rates.
- `GET /api/v1/usage/breakdown` — grouped breakdown (`group_by`: `model` | `agent` | `machine` | `project` | `session` | `day` | `hour` | `day_agent` | `hour_agent` | `day_model` | `hour_model` | `day_project` | `hour_project` | `day_machine` | `hour_machine`), including per-group `cache_saved_usd`, `avg_ttft_ms`, `avg_tps`, `peak_tps`, `tps_mode`. When `group_by=session`, subagents are rolled up into their root session and each group includes `session_meta` (`title`, `cwd`, `duration_sec`, `turn_count`, `subagent_count`, `first_at`, `last_at`).
- `GET /api/v1/usage/insight` — rich single-entity/slice analytics for drill-down drawers. Query params: `kind` (required: `model` | `agent` | `project` | `machine` | `day` | `rhythm` | `mover`), `key` (required except `rhythm`; for `kind=day` must be strict `YYYY-MM-DD`), `mover_dim` (`model` | `agent` | `project` | `machine`, when `kind=mover`), `weekday` (`0..6`, Mon..Sun), `hour` (`0..23`), `from` / `to` (RFC3339, max span 366 days), `prev_from` / `prev_to` (optional RFC3339 pair, max span 366 days), `machine_id`, `agent`, `tz_offset_min`. Returns `UsageInsightResponse` (`summary`, `baseline_summary`, `trend`, `previous_trend`, `hour_profile`, `weekday_profile`, `by_model`, `by_agent`, `by_project`, `by_machine`, `top_sessions`, `model_info`, `compare_models`, `prompt_tiers`, `extra`).
- `GET /api/v1/usage/pricing` — query the server's active model pricing & catalog table (`model_prices`, merging local overrides, LiteLLM, OpenRouter, and bundled seeds). Optional query `?model=<model_id>` returns the best-matching single model entry; omitting `model` returns all entries as `{ "models": [ ModelPriceInfo ] }` (including tiered long-context rates, 5m/1h cache rates, `context_window`, `max_output_tokens`, `released_at`, `capabilities`, `source`).
- `GET /api/v1/usage/session` — per-session token, cost & timing detail (automatically rolls in child events matching `parent_session_id`), returning durable `meta`, `summary` (including `avg_ttft_ms`/`p50`/`p90`, `avg_tps`/`peak_tps`, `cache_saved_usd`), `models`, `subagents`, bucketed `series`, per-call `context_trace` with `cache_anomaly_count`, and optional `context_breakdown` (latest active context-window semantic breakdown, with `context_limit` backfilled from `model_prices` when omitted).
- `GET /api/v1/usage/events` — cursor-paginated per-call usage records across devices and channels (`from`, `to`, `machine_id`, `agent`, `model`, `session_id`, `q`, `limit` default 50 max 200, opaque `cursor`). Initial page (empty cursor) also returns `total` and filtered `summary`; each item includes token breakdown, `context_tokens`, `effective_output`, `cache_hit_rate`, `estimated_cost_usd`, `cache_saved_usd`, `cost_source` (`reported|estimated|unpriced`), `prompt_tier`, `duration_ms`, `ttft_ms`, `streaming_ms`, `tps`, `tps_mode` (`stream|whole`), `buffered_tail`, and resolved `machine_name` / `session_title` / `cwd`.
- `GET /api/v1/sessions/history` — paginated full historical sessions index backed by SQLite `WAL` materialized `session_rollups` + `FTS5 trigram` search. Query params: `q` (title / cwd / session_id / machine / model), `machine_id`, `agent`, `from` / `to` (RFC3339), `sort` (`last_at` | `real_usage` | `cost` | `duration` | `tps`), `rollup_subagents` (`true` default | `false`), `limit` (default 30, max 100), `offset`. Returns `{ items, total, limit, offset, has_more }` with NULL/unmeasured TPS rows always sorted last.

Pricing sync on server (`cmd/server`):

- `--pricing-litellm-sync` / `AGENT_STATUS_PRICING_LITELLM_SYNC` (default `true`): syncs LiteLLM public `model_prices_and_context_window.json` (override via `--litellm-pricing-url` / `LITELLM_PRICING_URL`).
- `--pricing-sync` / `AGENT_STATUS_PRICING_SYNC` (default `true`): syncs OpenRouter model prices including `input_cache_read` and `input_cache_write`. After price updates, materialized `session_rollups` are automatically rebuilt.

## Zero-Friction Pairing, Release Proxy & Monitor Remote Ops (v2)

### One-Time Device Pairing

- `POST /api/v1/pairing-tokens` (auth required) — issues a 10-minute single-use pairing token (`pt_...`; only SHA-256 hash stored in SQLite) and returns ready-to-copy `linux_cmd` and `windows_cmd` that never include the master pre-shared key. Body: `{ "label": "...", "ttl_seconds": 600 }`.
- `POST /api/v1/pairing/exchange` (no master key; authenticates via single-use token) — atomically consumes the token and returns `{ server_url, key, machine_id, machine_name }`. Reusing or using an expired token returns `401`.
- `GET /api/v1/install.sh` / `GET /api/v1/install.ps1` — serves embedded install scripts directly from the central server for intranet / no-GitHub environments.

### Release Metadata & Direct Download

- `GET /api/v1/releases/latest` (auth required; optional `?refresh=1`) — fetches & caches latest release metadata (15-min TTL; supports GitHub Releases default with API asset `digest` parsing and `download_url`, HTTP mirror, or local directory via `--release-base-url` / `AGENT_STATUS_RELEASE_BASE_URL`).
- `GET /api/v1/releases/download?version=latest|<tag>&os=linux|windows&arch=amd64|arm64[&component=monitor|server|app]` (auth required) — validates strict OS/arch/tag allowlist. In default GitHub Releases mode (`--release-base-url` unset), immediately responds with `302 Found` to the upstream GitHub Release asset URL along with `X-Release-Version` and cached `X-Content-SHA256` so monitors/clients download directly without server relay; in local-directory or custom-mirror mode, verifies SHA-256, caches on disk (`--release-cache-dir`), and streams directly.

### Monitor Remote Management Commands (`app: "monitor"`)

Uses `/api/v1/machines/{id}/commands`, `/api/v1/monitor/ws`, `/api/v1/commands/pull`, `/api/v1/commands/{id}/result` (with structured `result_json` returned in `GET /api/v1/commands/{id}`):

- `get_usage_config` — returns current monitor `version`, `os`, `arch`, `usage_enabled`, `report_interval_sec`, `usage_interval_sec`, `usage_discover_sec`, `quota_enabled`, `quota_interval_sec`, `command_poll_sec`, `autostart_enabled`, `usage_disabled_agents`, `usage_wsl_mode`, and `usage_dirs` in `result_json`.
- `update_usage_config` — updates the usage switch, reporting/scanning/discovery periods, disabled agents, Windows subsystem scope, and monitor autostart. Period changes take effect in the running process; autostart is applied through the native Windows task or Linux user service.
- `rescan_usage` — with `reset_cursors=true`, clears local usage cursors and baselines for a full historical backfill. With `rescan_from_ms` and `rescan_to_ms`, performs a temporary date range scan without advancing the normal incremental cursors. The server deduplicates uploads idempotently.
- `get_status_config` — returns local `markers_dir`, decoupled `status_disabled_agents` / `status_modes`, and the full 26-agent probe matrix (`installed`, `hook_installed`, `paradigm`, `capabilities`, `config_path`).
- `setup_status_hooks` — updates `status_disabled_agents` / `status_modes` (persisted atomically to `monitor.json`) and runs safe idempotent hook/plugin install (`install_all`, `install_agents`) or uninstall (`uninstall_agents`) with automatic timestamped backups, reloading `StateEngine`.
- `self_update` — resolves target OS/arch release (following server `302` direct URL in GitHub mode or streaming in local-mirror mode, with automatic fallback to direct GitHub Releases and acceleration mirrors using local proxy settings), verifies `SHA-256`, runs `-self-check` preflight, atomically swaps executable with `.bak` auto-rollback on error, enters `awaiting_online`, and restarts cleanly until confirmed by the new version's heartbeat.

### Session Status Extensions (`Session` & `NotificationPayload`)

- Optional backward-compatible fields `confidence` (`"exact"` | `"inferred"`) and `attention_reason` (short human-readable confirm reason such as `等待命令审批` / `等待用户提问` / `等待方案审批`).
- Pure file/WAL inferred channels (`confidence: "inferred"`) only transition `working <-> idle` and never fabricate `done` or `confirm`.
- Subagent rows (`parent_session_id != ""`) remain in `WSSessionUpsert` for detail trees while solo subagent `done` transitions suppress standalone `WSNotification` pushes.

### Device Management & Subscription Quotas

- `PATCH /api/v1/machines/{id}` — locks a custom `machine_name` server-side so subsequent monitor heartbeats do not overwrite it.
- `DELETE /api/v1/machines/{id}` — permanently removes a machine and cascades its sessions, history, usage events, and quota snapshots.
- `POST /api/v1/quotas/report` — monitor batch upsert of subscription quota snapshots and per-machine diagnostics across 15 supported providers.
- `GET /api/v1/quotas` (optional `machine_id`, `agent`) — returns `{ quotas, diagnostics }` for the client quota page and low-balance alerts.
- Monitor command `refresh_quota` (optional `quota_agent`) — triggers an immediate remote quota refresh on a target machine.

## Skill Management (v1)

Centralized multi-device `SKILL.md` library, content-addressed bundle relay, versioned sync loop, optional public marketplace search, and Fail-Closed local deployment. Shared Go contract: `pkg/apitypes/skills.go`.

### Control Plane REST

| Endpoint | Methods | Description |
|----------|---------|-------------|
| `/api/v1/skills/config` | `GET` | Full configuration snapshot (`version`, `settings`, `skills`, `assignments`, `sources`, `machines`). |
| `/api/v1/skills/settings` | `GET`, `PUT`, `PATCH` | Read, full-replace (`PUT`), or partial-merge (`PATCH`) global skill settings (`default_deploy_mode`, `enable_public_markets`, `enable_skills_sh`, `enable_clawhub`, `auto_check_updates`, `block_high_risk_by_default`, `agent_deploy_modes`, `custom_clients`). |
| `/api/v1/skills` | `GET`, `POST` | List managed skill records (optional `?scope=&machine_id=&project_id=&q=`) or upsert a `SkillRecord`. |
| `/api/v1/skills/{id}` | `GET`, `PUT`, `PATCH`, `DELETE` | Inspect, update, or remove a single skill record. |
| `/api/v1/skills/assignments` | `GET`, `PUT`, `DELETE` | Query (`?skill_id=&machine_id=&client_id=&scope=&project_id=`), upsert, or delete skill enablement rules (`scope` is `global` or `project`; `device_local` skills use `scope: "global"` with `machine_id`). |
| `/api/v1/skills/assignments/{id}` | `DELETE` | Delete one assignment by ID. |
| `/api/v1/skills/assignments/batch` | `POST` | Atomically upsert multiple `SkillAssignment` items. |
| `/api/v1/skills/sources` | `GET`, `POST` | List or create custom private Git sources (write-only `token` / `secret_value` encrypted at rest with AES-256-GCM; plaintext is never returned). |
| `/api/v1/skills/sources/{id}` | `GET`, `PUT`, `PATCH`, `DELETE` | Inspect, update, or remove a custom source. |

Every mutating endpoint atomically bumps `config_version` and emits WS `skill_config_updated` to both App and Monitor channels.

### Content-Addressed Bundles

Skill directory trees are stored on disk under `<dbDir>/skill-bundles/<sha256>.tar.gz` (overridable via `AGENT_STATUS_SKILL_BUNDLE_DIR`) rather than SQLite blobs, and `/api/v1/skills/bundles/` bypasses HTTP `gzip` response compression.

- `POST /api/v1/skills/bundles` / `POST /api/v1/skills/bundles/{sha256}` — accepts raw `.tar.gz`/`.zip` or `multipart/form-data` (`file` or `bundle`), enforces hard archive limits (default `20 MiB` compressed, `64 MiB` uncompressed, `500` files) and blocks Zip-Slip/Tar-Slip, symlinks, hardlinks, and device nodes. Unpacks to a temporary directory, parses `SKILL.md`, computes deterministic CRLF-normalized `tree_sha256`, runs static security auditing, repacks canonical `.tar.gz`, and returns `SkillBundleUploadResponse` (with `bundle`, `audit`, `suggested_slug`, `markdown_body`, `warnings`).
- `GET` / `HEAD /api/v1/skills/bundles/{sha256}` — validates strict 64-char lowercase hex SHA-256 and streams raw `application/gzip` with `X-Content-SHA256`. Unreferenced orphan bundles older than the GC grace period (1 hour) are cleaned up automatically.

### Monitor Sync, Reporting & Machine Status

- `GET /api/v1/skills/sync?machine_id=<id>[&since_version=<n>]` — returns `SkillConfigSyncEnvelope` (`settings`, `skills`, `assignments`, `sources`, `project_roots`, and machine-scoped `resolved_secrets`), or `304 Not Modified` when `since_version >= current_version`.
- `POST /api/v1/skills/report` — monitor push of `SkillReportRequest` (`SkillMachineStatus` including detected agents, Orca/WSL targets, managed/unmanaged counts, and Fail-Closed `conflicts`); returns `{ "ok": true, "config_version": <latest> }` and broadcasts WS `skill_status_updated`.
- `GET /api/v1/skills/machines` / `GET /api/v1/skills/machines/{machine_id}` — multi-machine skill sync overview and single-machine detail.
- `POST /api/v1/skills/machines/{machine_id}/sync` / `POST /api/v1/skills/sync/trigger` — immediately push `skill_config_updated` wake-ups to one machine or all online monitors.

### Discovery, Fetch Preview, Install, Import & Updates

- `GET /api/v1/skills/discover?q=<query>&source=all|skills.sh|skills_sh|clawhub&limit=20` — proxies public search against `skills.sh` and `ClawHub` (max `limit=50`, 8s timeout; upstream endpoints overridable via `AGENT_STATUS_SKILLS_SH_SEARCH_URL` / `AGENT_STATUS_CLAWHUB_SEARCH_URL`). Returns `403` (`discovery_disabled`) with zero outbound requests when `enable_public_markets` is `false`.
- `POST /api/v1/skills/fetch` (alias `POST /api/v1/skills/preview`) — parses universal paste inputs (`owner/repo`, `owner/repo@skill`, GitHub/GitLab/Gitee/Git URLs, `npx skills add ...`), enforces DNS + IP SSRF checks and hardened `git clone` (`core.hooksPath=/dev/null`, `core.symlinks=false`, `protocol.file.allow=never`), audits the skill, caches its canonical bundle, and returns `SkillFetchPreviewResponse` (or `available_paths` for multi-skill repos).
- `POST /api/v1/skills/install` — persists a fetched or uploaded bundle as a `SkillRecord` (+ optional `assignments`). Server re-audits authoritatively and returns `422` (`high_risk_blocked`) when high-risk findings exist unless `allow_high_risk: true` (or `confirm_high_risk: true`) is explicitly passed.
- `POST /api/v1/skills/import/commit` — atomically commits locally scanned skills and assignments uploaded by a monitor.
- `POST /api/v1/skills/check-updates` — manually checks upstream Git commits (`git ls-remote`) for selected or all remote-tracked skills.

### Skill Remote Monitor Commands (`app: "monitor"`, `payload.skill`)

Dispatched via `POST /api/v1/machines/{id}/commands` with `CommandPayload.skill` (`SkillCommandPayload`). Long-running commands renew leases via `/progress` using stages `fetching | auditing | unpacking | syncing`; all results stay under the `256 KiB` `result_json` budget:

| Command `type` | Purpose |
|----------------|---------|
| `skill_scan` | Read-only scan of local coding-agent skill directories (native, Orca multi-account, WSL, project roots) with `tree_sha256` deduplication and conflict detection. |
| `skill_import_commit` | Pack, upload content-addressed bundles, commit selected local candidates to the hub, and optionally relink scattered copies. |
| `skill_preview_apply` | Dry-run diff preview (`apply: false`) or immediate convergence apply (`apply: true`) against the synced desired state. |
| `skill_fetch_source` | Fetch an intranet or private Git skill from a reachable monitor, run static audit, and upload the canonical bundle to the server. |
| `skill_read_file` | Read-only on-demand preview of a single file inside a skill directory (capped at `48 KiB`, binary-safe). |
| `skill_resolve_conflict` | Resolve a Fail-Closed disk conflict via `keep_local`, `adopt_to_hub`, or `snapshot_and_overwrite`. |
| `skill_check_updates` | Check upstream updates from the target machine for locally reachable private sources. |
| `skill_list_snapshots` | List rolling local skill directory snapshots (max 10 per machine). |
| `skill_restore_snapshot` | Safely roll back a skill target directory from a snapshot ID (with `pre_restore` safety backup and optional CAS `expected_tree_sha256`). |





## `POST /api/v2/sessions/sync`

新版监测端使用基线和增量同步会话状态。`generation`（状态代次）在每次监测端启动时重新生成，`sequence`（事件序号）从 `1` 开始，基线必须使用序号 `1`。

```json
{
  "sync_protocol_version": 1,
  "mode": "delta",
  "machine_id": "machine-1",
  "machine_name": "开发机",
  "platform": "linux",
  "generation": "random-generation",
  "sequence": 2,
  "reported_at_ms": 0,
  "sessions": [],
  "removed": [{"agent": "codex", "session_id": "session-1"}]
}
```

服务端按设备、代次和序号幂等处理重复请求；序号跳跃、旧代次或同序号不同内容会返回 `resync_required: true`。

## `POST /api/v2/monitor/heartbeat`

轻量心跳只携带设备信息、当前代次、最后确认序号和会话数量，不携带会话列表。
