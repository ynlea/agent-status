<div align="center">

<a href="#gh-light-mode-only">
  <img src="docs/images/readme/wordmark-light.svg#gh-light-mode-only" alt="Agent-Status · Qingya" width="360">
</a>
<a href="#gh-dark-mode-only">
  <img src="docs/images/readme/wordmark-dark.svg#gh-dark-mode-only" alt="Agent-Status · Qingya" width="360">
</a>

### Monitor coding agents across devices, observe token usage, cost, and subscription quotas

Multi-Agent Status · Usage Insights · Subscription Quotas · Skill Management · Remote Ops

<br />

[![Release](https://img.shields.io/github/v/release/ynlea/agent-status?label=release)](https://github.com/ynlea/agent-status/releases)
[![Release CI](https://img.shields.io/github/actions/workflow/status/ynlea/agent-status/release.yml?label=release%20CI)](https://github.com/ynlea/agent-status/actions/workflows/release.yml)
[![Stars](https://img.shields.io/github/stars/ynlea/agent-status?style=flat&label=stars)](https://github.com/ynlea/agent-status/stargazers)
[![Go](https://img.shields.io/badge/Go-1.22+-00ADD8?style=flat&logo=go&logoColor=white)](go.mod)
[![Flutter](https://img.shields.io/badge/Flutter-3.50+-02569B?style=flat&logo=flutter&logoColor=white)](mobile/pubspec.yaml)
[![Agents](https://img.shields.io/badge/Agents-26%20Supported-10B981?style=flat)](#features)

<br />

**[Downloads](https://github.com/ynlea/agent-status/releases/latest)** ·
**[Install Guide](docs/install.md)** ·
**[API Contract](docs/api.md)** ·
[Quick Start](#quick-start) ·
[Features](#features) ·
[简体中文](README.md)

<br />

<img src="docs/images/readme/hero-split.webp" alt="Qingya overview dashboard, half in the light theme and half in the dark theme" width="100%">

</div>

**Agent Status (Qingya / 轻芽)** is a self-hosted multi-device monitoring and observability stack for coding agents, combining a Go + SQLite central server, a lightweight local daemon (`agent-status-monitor`), and the cross-platform Flutter client **Qingya**. Through a local atomic signal bus and passive read-only log scanning, it tracks live session status and token consumption across **26 coding agents** plus subscription quota windows across **15 providers**—delivered to Windows Desktop (with a bundled local monitor, tray icon, and Dynamic Island), Android, and Web preview.

> [!TIP]
> Download the Windows installer (`qingya-windows-setup.exe`) and Android APK (`qingya-android-release.apk`) from **[Releases](https://github.com/ynlea/agent-status/releases/latest)**, read the **[Install Guide](docs/install.md)** (Chinese), or inspect the **[API Contract](docs/api.md)** and **[OpenAPI Spec](api/openapi.yaml)**.

## Highlights

<table>
<tr>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/usage.narrow.webp">
  <img src="docs/images/readme/usage.webp" alt="Usage insights with multi-period token trends, cache efficiency, and multi-dimensional rankings">
</picture>
<p align="center"><b>Usage insights</b><br />Multi-period token trends, cache hit efficiency, token anatomy, and cross-filtered rankings by model, agent, device, and project</p>
</td>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/records.narrow.webp">
  <img src="docs/images/readme/records.webp" alt="Request records with per-call tokens, cache hit rate, and estimated cost">
</picture>
<p align="center"><b>Request records</b><br />Filter near-real-time calls by device, agent, model, or keyword with per-request tokens, cache hit rate, and estimated cost</p>
</td>
</tr>
<tr>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/sessions.narrow.webp">
  <img src="docs/images/readme/sessions.webp" alt="Session history archive across agents with sub-agent rollups, duration, tokens, and cost">
</picture>
<p align="center"><b>Sessions &amp; history</b><br />Live active sessions and full searchable history with sub-agent rollups, duration tracking, and per-session usage curves</p>
</td>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/quotas.narrow.webp">
  <img src="docs/images/readme/quotas.webp" alt="Subscription quotas with remaining window percentages, reset countdowns, and diagnostics">
</picture>
<p align="center"><b>Subscription quotas</b><br />Track remaining capacity windows, reset countdowns, low-balance alerts, and local provider diagnostics across machines</p>
</td>
</tr>
<tr>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/devices.narrow.webp">
  <img src="docs/images/readme/devices.webp" alt="Device detail with remote ops actions, local quotas, and 7-day usage trend">
</picture>
<p align="center"><b>Device fleet &amp; remote ops</b><br />Monitor online nodes, onboard machines with one-time pairing tokens, and trigger remote self-updates, channel toggles, or rescans</p>
</td>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/island.narrow.webp">
  <img src="docs/images/readme/island.webp" alt="Windows Desktop Dynamic Island showing light notification announcement and dark expanded panel">
</picture>
<p align="center"><b>Desktop Dynamic Island</b><br />Always-on-top Windows capsule with compact strip, hover preview, live announcement banner, and expanded status panel</p>
</td>
</tr>
</table>

<div align="center">
  <picture>
    <source media="(max-width: 480px)" srcset="docs/images/readme/mobile.narrow.webp">
    <img src="docs/images/readme/mobile.webp" alt="Qingya mobile layouts across overview, dark usage insights, device fleet, and dark subscription quotas" width="88%">
  </picture>
  <p><b>Desktop &amp; mobile</b><br />Adaptive layouts across Windows Desktop and Android with light/dark themes and a floating glass dock</p>
</div>

## Quick Start

### Install the server (native binaries, no Docker required)

Install the binary and register a user-level background service (`systemd --user` on Linux or hidden Task Scheduler entry on Windows):

```bash
# Linux
curl -fsSL https://raw.githubusercontent.com/ynlea/agent-status/main/scripts/install.sh | bash
```

```powershell
# Windows PowerShell
irm https://raw.githubusercontent.com/ynlea/agent-status/main/scripts/install.ps1 | iex
```

If you prefer Docker Compose for the central server:

```bash
export AGENT_STATUS_KEY="$(openssl rand -hex 24)"
docker compose up -d --build
```

Verify health at `http://127.0.0.1:29125/healthz` (or `:8080/healthz` under Docker Compose) — expected response is `ok`.

### Onboard devices with one-time pairing (recommended)

In the Qingya client, open **Devices → Add Device** to generate a **10-minute one-time pairing command**. The server mirrors release scripts and binaries locally (`--from-server`), so target machines need neither direct GitHub access nor your plaintext master key:

```bash
# Run on a Linux host
curl -fsSL 'https://<your-server>/api/v1/install.sh' | bash -s -- \
  --server 'https://<your-server>' --pair-token '<one-time-token>' --from-server
```

```powershell
# Run on a Windows PowerShell host
$s='https://<your-server>'; irm "$s/api/v1/install.ps1" -OutFile "$env:TEMP\as-install.ps1"; & "$env:TEMP\as-install.ps1" -Server $s -PairToken '<one-time-token>' -FromServer
```

Once paired, you can trigger monitor self-updates (`self_update`), enable/disable usage channels, rescan history, or refresh quotas directly from the client.

### Qingya client (Windows Desktop & Android)

Download the installer from **[Releases](https://github.com/ynlea/agent-status/releases/latest)** and sign in with your server URL and `AGENT_STATUS_KEY`:

- **Windows Desktop (`qingya-windows-setup.exe`)**: Bundles `agent-status-monitor.exe` and automatically manages local monitoring once connected (cleaning up legacy standalone scheduled tasks). Closing the main window minimizes to the system tray while keeping the Dynamic Island active.
- **Android (`qingya-android-release.apk`)**: Tiered native notifications (red `confirm` alerts enabled by default) and in-app release updates. Set battery optimization to unrestricted so WebSocket delivery stays reliable.
- **Web preview**: Build and serve a read-only browser preview using `mobile/Dockerfile.web`.

See **[docs/install.md](docs/install.md)** and **[docs/deploy.md](docs/deploy.md)** for full flags, local builds, and reverse-proxy setups.

> [!IMPORTANT]
> Back up `AGENT_STATUS_KEY` and never expose plaintext HTTP to the public internet. Place the server behind an HTTPS reverse proxy, Cloudflare Tunnel, or a private mesh such as Tailscale / Headscale.

## Features

- **Multi-agent status & remote ops**: Unified status engine covering 26 coding agents (Claude Code, Codex, Antigravity, Gemini CLI, Copilot CLI, OpenCode, Pi, Oh My Pi, OmO, DeepSeek Harness, Kimi, Qwen, OpenClaw, Hermes, Cline, Roo Code, Kilo, Amp, Droid, Goose, Zed, Kiro, Grok, ZCode, CodeBuddy, WorkBuddy) over a local atomic signal bus (`~/.agent-status/markers/`), with `setup --all` installation/clean uninstall, one-time pairing, remote monitor commands, and server-side local release mirroring.
- **Usage observability & subscription quotas**: Dual-frequency read-only incremental scanning of JSONL/compressed logs, SQLite databases, and Windows WSL distros; near-real-time request records; 24-week calendar heatmaps, 7×24 activity rhythms, token anatomy bars, and cross-filtered rankings; automatic OpenRouter / LiteLLM price-book syncing for cost estimation; and live quota tracking across 15 providers (Antigravity, Codex, Claude, Copilot, Gemini, Cline, Kilo, OpenCode, Kimi, Droid, Hermes, ZCode, Amp, Kiro, Grok).
- **Multi-agent skill management & safe sync**: Independent central skill library (`~/.qingya/skills/`) with server-hosted content-addressed bundle relay (`<dbDir>/skill-bundles/<sha256>.tar.gz`) for cross-device convergence; supports local scan & SHA-256 dedup import, universal paste (`owner/repo`, `owner/repo@skill`, Git URLs, `npx skills add`), local `.zip`/`.tar.gz` upload, encrypted private Git sources, and toggleable `skills.sh`/`ClawHub` search; includes a pure-Go tiered static security auditor (hard-blocking Zip-Slip/Tar-Slip and escaping symlinks, flagging hidden Unicode/Bidi, piped `curl | sh`, credential exfiltration, and prompt-injection overrides); enforces `merge` single-skill adaptive deployment across coding agents, Orca multi-account roots, separated Windows/WSL targets, and explicit project roots with shared `~/.agents/skills/` refcount arbitration, Fail-Closed 3-way conflict resolution, rolling 10-snapshot rollback, desktop 3-tab console (`Library / Discover / Agents`), mobile quick console, and `agent-status-monitor skill` CLI.
- **Cross-platform client & privacy boundary**: Windows Desktop collapsible sidebar, `Ctrl+K` command palette, Dynamic Island, and managed local monitor; Android floating liquid-glass navigation bar with per-device/per-agent/DND notification rules; reports only machine IDs, short project names, states, and short summaries—never full conversation transcripts or raw prompts.

## Architecture

```text
Workstations / Servers (Linux · Windows · WSL)
  └─ agent-status-monitor
       ├─ Unified status engine (Hooks · Plugins · Atomic marker bus · File watchers)
       ├─ Passive usage scanner (26 agents: JSONL · SQLite · WSL incremental cursors)
       ├─ Subscription quota probes (15 CLI / API providers)
       └─ Skill controller (~/.qingya/skills store · adaptive merge deploy · snapshots)
             │  HTTPS / Tailscale (Bearer Key · One-time pairing)
             ▼
       agent-status-server (Single Go binary · SQLite WAL)
         ├─ State aggregation & WebSocket hub (/api/v1/ws)
         ├─ Idempotent usage storage & OpenRouter pricing sync
         ├─ Skill library metadata, content-addressed bundles (/api/v1/skills/bundles) & sync
         ├─ Remote command queue & local release mirror (/api/v1/releases)
         └─ Qingya Client (Windows Desktop + Dynamic Island / Android / Web)
```

- **Zero-dependency single binaries**: Both server and monitor compile with `CGO_ENABLED=0` and pure-Go SQLite (`modernc.org/sqlite`), requiring no external database or container runtime.
- **Decoupled local signal bus**: Agent hooks and plugins only write atomic local marker files without making network calls or touching credentials; the monitor daemon aggregates, verifies process liveness, and reports upstream.

## Documentation

| Guide | Topics |
| --- | --- |
| [Install & Local Management](docs/install.md) | Linux/Windows installers, one-time pairing, usage rebuild, 26-agent log directories, skill CLI, and release assets (ZH) |
| [Manual Deploy & Ops](docs/deploy.md) | Go & Docker Compose flags, hook wiring, WSL modes, remote access, privacy, and notification defaults (ZH) |
| [API Contract (v1)](docs/api.md) | Authentication, session state semantics, REST endpoints (status/usage/quotas/skills), remote commands, and WebSocket events |
| [OpenAPI Spec](api/openapi.yaml) | Machine-readable HTTP API schema |
| [Qingya Client Guide](mobile/README.md) | Running Flutter locally, Windows packaging script, and mock server integration (ZH) |
| [Example Configs](configs/monitor.example.json) | Monitor config template plus [Claude Hooks](configs/claude-hooks.example.json) and [DeepSeek Harness Hooks](configs/dsh-hooks.example.json) |

## Development

Local development requires **Go 1.22+** and **Flutter 3.50+** (for the client):

```bash
# Test and build Go server & monitor
go test ./...
./scripts/release-build.sh

# Run in-memory mock server for UI development
go run ./cmd/mock -addr :8080 -key dev-secret

# Run Qingya Flutter client
cd mobile && flutter pub get && flutter run
```

Windows desktop packaging lives in `mobile/scripts/package_windows.ps1`. Pushing a `v*` tag triggers `.github/workflows/release.yml` to build Linux/Windows Go binaries, the signed Android APK, and the Windows desktop setup executable.

## Status Semantics & Acknowledgements

| State | Color | Meaning |
| --- | --- | --- |
| `confirm` | Red | Needs human confirmation or approval on the host (highest priority, alert enabled by default) |
| `working` | Yellow | Agent is actively running tools or generating |
| `done` | Green | Current task just completed |
| `idle` | Gray | No active work |

Client visual hierarchy and README layout are inspired by [oh-my-cpa](https://github.com/WizisCool/oh-my-cpa).
