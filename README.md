<div align="center">

<a href="#gh-light-mode-only">
  <img src="docs/images/readme/wordmark-light.svg#gh-light-mode-only" alt="Agent-Status · 轻芽" width="360">
</a>
<a href="#gh-dark-mode-only">
  <img src="docs/images/readme/wordmark-dark.svg#gh-dark-mode-only" alt="Agent-Status · 轻芽" width="360">
</a>

### 统一监控多端编码 Agent 状态，实时洞察 Token 用量、成本与订阅额度

多端状态 · 用量洞察 · 订阅额度 · 技能管理 · 远程运维

<br />

[![Release](https://img.shields.io/github/v/release/ynlea/agent-status?label=release)](https://github.com/ynlea/agent-status/releases)
[![Release CI](https://img.shields.io/github/actions/workflow/status/ynlea/agent-status/release.yml?label=release%20CI)](https://github.com/ynlea/agent-status/actions/workflows/release.yml)
[![Stars](https://img.shields.io/github/stars/ynlea/agent-status?style=flat&label=stars)](https://github.com/ynlea/agent-status/stargazers)
[![Go](https://img.shields.io/badge/Go-1.22+-00ADD8?style=flat&logo=go&logoColor=white)](go.mod)
[![Flutter](https://img.shields.io/badge/Flutter-3.50+-02569B?style=flat&logo=flutter&logoColor=white)](mobile/pubspec.yaml)
[![Agents](https://img.shields.io/badge/Agents-26%20Supported-10B981?style=flat)](#核心特性)

<br />

**[下载客户端](https://github.com/ynlea/agent-status/releases/latest)** ·
**[安装指南](docs/install.md)** ·
**[API 契约](docs/api.md)** ·
[快速开始](#快速开始) ·
[核心特性](#核心特性) ·
[English](README.en.md)

<br />

<img src="docs/images/readme/hero-split.webp" alt="轻芽总览仪表盘，左半为浅色主题，右半为深色主题" width="100%">

</div>

**Agent Status（轻芽）** 是一套自托管的多端编码 Agent 状态监控与用量可观测系统，由 Go + SQLite 中心服务端、轻量监测端 `agent-status-monitor` 与跨平台 Flutter 客户端 **轻芽（Qingya）** 组成。监测端通过本地原子信号总线与只读日志扫描，统一采集 26 个主流编码 Agent 的实时会话状态、Token 消耗与 15 个渠道的订阅额度；客户端覆盖 Windows 桌面端（内置本机采集、系统托盘与桌面灵动岛）、Android 移动端与 Web 预览，帮助你随时掌握哪台机器需要人工确认、花了多少 Token 与各订阅窗口余量。

> [!TIP]
> 前往 **[Releases](https://github.com/ynlea/agent-status/releases/latest)** 直接下载 Windows 安装包（`qingya-windows-setup.exe`）与 Android APK（`qingya-android-release.apk`），完整部署与配对步骤见 **[一键安装指南](docs/install.md)**，接口定义见 **[API 契约](docs/api.md)** 与 **[OpenAPI 规范](api/openapi.yaml)**。

## 界面一览

<table>
<tr>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/usage.narrow.webp">
  <img src="docs/images/readme/usage.webp" alt="用量分析：多周期 Token 趋势、五段词元构成与多维排行">
</picture>
<p align="center"><b>用量洞察</b><br />多周期趋势曲线、缓存命中效率、词元构成与模型/渠道/项目多维排行</p>
</td>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/records.narrow.webp">
  <img src="docs/images/readme/records.webp" alt="调用记录：按设备、代理与模型筛选的准实时调用明细">
</picture>
<p align="center"><b>调用记录</b><br />按设备、渠道、模型与关键词筛选每次调用的 Token、缓存命中率与估算费用</p>
</td>
</tr>
<tr>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/sessions.narrow.webp">
  <img src="docs/images/readme/sessions.webp" alt="全量历史会话：多代理归档、子会话归并、耗时与费用">
</picture>
<p align="center"><b>会话与历史追踪</b><br />实时活跃会话与全量历史归档，支持子代理合并、多维排序与单会话用量曲线</p>
</td>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/quotas.narrow.webp">
  <img src="docs/images/readme/quotas.webp" alt="订阅额度：各代理窗口余量、重置倒计时与本机诊断">
</picture>
<p align="center"><b>订阅额度监控</b><br />集中查看多设备已登录代理的窗口余量、重置倒计时、低额预警与未登录诊断</p>
</td>
</tr>
<tr>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/devices.narrow.webp">
  <img src="docs/images/readme/devices.webp" alt="设备详情与远程管理：远程升级、启停渠道、重扫与近 7 天用量">
</picture>
<p align="center"><b>设备集群与远程运维</b><br />多端在线状态、一次性配对接入，以及客户端一键远程升级、渠道配置与重扫</p>
</td>
<td width="50%" valign="top">
<picture>
  <source media="(max-width: 480px)" srcset="docs/images/readme/island.narrow.webp">
  <img src="docs/images/readme/island.webp" alt="桌面灵动岛：浅色通知播报态与深色展开面板态">
</picture>
<p align="center"><b>桌面灵动岛</b><br />Windows 桌面常驻顶部胶囊，支持精简细条、悬停预览、通知播报与展开面板</p>
</td>
</tr>
</table>

<div align="center">
  <picture>
    <source media="(max-width: 480px)" srcset="docs/images/readme/mobile.narrow.webp">
    <img src="docs/images/readme/mobile.webp" alt="轻芽手机端界面：总览、深色用量洞察、设备集群与深色订阅额度" width="88%">
  </picture>
  <p><b>桌面与移动端</b><br />Windows 桌面端与 Android 移动端统一自适应布局，支持浅色 / 深色双主题与悬浮液态底栏</p>
</div>

## 快速开始

### 服务端一键安装（原生二进制，不走 Docker）

在中心主机上直接安装并注册用户级常驻服务（Linux `systemd --user` / Windows 隐藏计划任务）：

```bash
# Linux
curl -fsSL https://raw.githubusercontent.com/ynlea/agent-status/main/scripts/install.sh | bash
```

```powershell
# Windows PowerShell
irm https://raw.githubusercontent.com/ynlea/agent-status/main/scripts/install.ps1 | iex
```

若偏好容器部署服务端，也可使用根目录 `docker-compose.yml`：

```bash
export AGENT_STATUS_KEY="$(openssl rand -hex 24)"
docker compose up -d --build
```

安装完成后访问 `http://127.0.0.1:29125/healthz`（或容器默认 `:8080/healthz`）确认返回 `ok`。

### 一次性配对接入设备（推荐，无外网/无代理可用）

在轻芽客户端「设备」页点击 **添加设备**，可生成 **10 分钟一次性配对命令**（不含明文主密钥，脚本与二进制均由服务端本地软件源直接转发）：

```bash
# Linux 目标机执行
curl -fsSL 'https://<你的服务端地址>/api/v1/install.sh' | bash -s -- \
  --server 'https://<你的服务端地址>' --pair-token '<一次性配对码>' --from-server
```

```powershell
# Windows PowerShell 目标机执行
$s='https://<你的服务端地址>'; irm "$s/api/v1/install.ps1" -OutFile "$env:TEMP\as-install.ps1"; & "$env:TEMP\as-install.ps1" -Server $s -PairToken '<一次性配对码>' -FromServer
```

接入后，客户端内可直接对单台设备下发 `self_update`（远程升级）、启停采集渠道、重扫用量或刷新订阅额度，无需再次登录目标机。

### 轻芽客户端（Windows 桌面端 & Android）

从 **[Releases](https://github.com/ynlea/agent-status/releases/latest)** 下载对应安装包，填写服务端地址与 `AGENT_STATUS_KEY` 即可接入：

- **Windows 桌面端（`qingya-windows-setup.exe`）**：内置 `agent-status-monitor.exe`，配置连接后自动托管本机采集并清理旧的独立计划任务；关闭窗口默认缩至系统托盘，保持灵动岛与通知运行。
- **Android 客户端（`qingya-android-release.apk`）**：原生分级通知（默认红灯 `confirm` 响铃提醒），支持应用内检查更新；建议在系统电池设置中设为无限制后台。
- **Web 预览容器**：仓库提供 `mobile/Dockerfile.web`，支持以只读预览方式部署浏览器端看板。

更多参数与本地编装路径见 **[一键安装指南](docs/install.md)** 与 **[手动部署说明](docs/deploy.md)**。

> [!IMPORTANT]
> 请妥善保管 `AGENT_STATUS_KEY`，切勿在无 TLS 加密的公网环境明文暴露服务端口；外网访问建议搭配 HTTPS 反向代理、Cloudflare Tunnel 或 Tailscale / Headscale 私有网络。

## 核心特性

- **多代理状态监控与远程运维**：内置覆盖 26 个主流编码 Agent（Claude Code、Codex、Antigravity、Gemini CLI、Copilot CLI、OpenCode、Pi、Oh My Pi、OmO、DeepSeek Harness、Kimi、Qwen、OpenClaw、Hermes、Cline、Roo Code、Kilo、Amp、Droid、Goose、Zed、Kiro、Grok、ZCode、CodeBuddy、WorkBuddy）的统一状态引擎与本地原子信号总线（`~/.agent-status/markers/`）；支持 `setup --all` 一键挂载与带备份卸载、一次性配对接入、客户端远程管理命令，以及服务端本地全量软件源自动同步。
- **全链路用量洞察与订阅额度**：监测端双频只读增量扫描本地日志、压缩会话、SQLite 与 Windows WSL 发行版目录，准实时推送调用记录并幂等落库；客户端提供多周期趋势图、24 周日历热力图、7×24 工作节律、五段词元构成与交叉筛选多维排行；自动同步 OpenRouter / LiteLLM 模型价表估算费用，并支持 15 个代理渠道（Antigravity、Codex、Claude、Copilot、Gemini、Cline、Kilo、OpenCode、Kimi、Droid、Hermes、ZCode、Amp、Kiro、Grok）的订阅窗口额度监控与低余量预警。
- **多代理技能管理与安全同步**：独立本地中央受管库（`~/.qingya/skills/`），配合服务端内容寻址归档中转（`<dbDir>/skill-bundles/<sha256>.tar.gz`）实现跨设备自动收敛；支持本机扫描去重导入、万能粘贴（`owner/repo`、`owner/repo@skill`、Git URL、`npx skills add`）、本地 `.zip`/`.tar.gz` 上传、私有 Git 源与可关闭的 `skills.sh`/`ClawHub` 在线检索；内置纯 Go 分级静态安全审计（硬阻断 Zip-Slip/Tar-Slip 与逃逸软链，检出隐藏 Unicode/Bidi、`curl | sh`、凭据外传与提示词覆盖）；严格采用 `merge` 单技能自适应分发（覆盖原生代理、`Orca` 多账号、`Windows`/`WSL` 分离目标与显式项目目录）、共享 `~/.agents/skills/` 引用计数仲裁、Fail-Closed 冲突三选一与滚动快照回滚，提供桌面端三标签页（`技能库 / 发现安装 / 代理目录`）、移动端快捷控台与 `agent-status-monitor skill` 命令行。
- **跨端客户端与私有化边界**：桌面端支持可折叠侧栏、`Ctrl+K` 命令面板、桌面灵动岛与内置本机监测托管；移动端提供悬浮毛玻璃底栏、骨架屏平滑过渡与按设备/渠道/免打扰时段细化的本地通知；严格守住隐私边界，仅上报机器标识、项目短名、状态与短摘要，不上传对话全文或完整提示词。

## 架构概览

```text
开发机 / 服务器 (Linux · Windows · WSL)
  └─ agent-status-monitor
       ├─ 统一状态引擎 (Hook / 插件 / 本地原子标记总线 / 文件监听)
       ├─ 被动用量扫描 (26 代理 JSONL · SQLite · WSL 双频增量采集)
       ├─ 订阅额度探针 (15 渠道 CLI / API 窗口余量)
       └─ 技能控制器 (本地中央库 ~/.qingya/skills · 自适应投影 · 快照回滚)
             │  HTTPS / Tailscale (Bearer Key · 一次性配对)
             ▼
       agent-status-server (Go 单二进制 · SQLite WAL)
         ├─ 状态汇总与 WebSocket 推送 (/api/v1/ws)
         ├─ 用量事件幂等入库与 OpenRouter 价表同步
         ├─ 技能库元数据、内容寻址归档 (/api/v1/skills/bundles) 与版本同步
         ├─ 远程命令队列与本地全量软件源镜像 (/api/v1/releases)
         └─ 轻芽客户端 (Windows 桌面 + 灵动岛 / Android / Web)
```

- **单二进制零依赖**：服务端与监测端均采用 `CGO_ENABLED=0` 静态编译与纯 Go SQLite（`modernc.org/sqlite`），开箱即跑，无需额外数据库或容器编排。
- **解耦的本地信号总线**：各 Agent 的 Hook 与插件只写本地原子标记文件，不发起网络请求也不接触主密钥，由监测端统一聚合上报并做进程存活性校准。

## 文档导航

| 文档 | 内容 |
| --- | --- |
| [一键安装与本机管理](docs/install.md) | Linux / Windows 安装器、一次性配对接入、重建用量、26 代理日志目录、技能管理 CLI 与发版资产说明 |
| [手动部署与运维](docs/deploy.md) | Go 源码与 Docker Compose 启动参数、Hook 挂载、WSL 配置、外网访问与隐私/通知策略 |
| [API 契约（v1）](docs/api.md) | 认证方式、状态枚举、状态/用量/历史/额度/技能管理 REST 接口、远程命令与 WebSocket 事件格式 |
| [OpenAPI 规范](api/openapi.yaml) | 机器可读的完整 HTTP 接口定义 |
| [监测端轻量化设计](docs/monitor-lightweight-design.md) | 事件驱动采集、会话同步协议、检查点、资源预算与兼容边界 |
| [监测端轻量化实施计划](docs/monitor-lightweight-implementation-plan.md) | 从服务端协议到监测端切换的分阶段实施与发布闸门 |
| [轻芽客户端说明](mobile/README.md) | Flutter 运行方式、Windows 桌面端打包脚本与本地联调指引 |
| [示例配置](configs/monitor.example.json) | 监测端配置模板，以及 [Claude Hooks](configs/claude-hooks.example.json) / [DeepSeek Harness Hooks](configs/dsh-hooks.example.json) 示例 |

## 开发与构建

本地开发需要 **Go 1.22+** 与 **Flutter 3.50+**（客户端）：

```bash
# 后端与监测端测试、构建
go test ./...
./scripts/release-build.sh

# 启动内存态 Mock 服务用于客户端联调
go run ./cmd/mock -addr :8080 -key dev-secret

# 运行轻芽 Flutter 客户端
cd mobile && flutter pub get && flutter run
```

Windows 桌面端打包与安装器脚本见 `mobile/scripts/package_windows.ps1`；推送 `v*` 标签后由 `.github/workflows/release.yml` 自动构建多平台 Go 二进制、Android APK 与 Windows 安装包并发布到 GitHub Releases。

## 状态语义与致谢

| 状态 | 标识 | 含义 |
| --- | --- | --- |
| `confirm` | 红灯 | 等待人工回到本机确认或审批（合并优先级最高，默认触发响铃通知） |
| `working` | 黄灯 | Agent 正在执行工具调用或推理 |
| `done` | 绿灯 | 本轮任务刚完成 |
| `idle` | 灰/空 | 无活跃任务或会话已空闲 |

客户端视觉秩序与文档排版参考了 [oh-my-cpa](https://github.com/WizisCool/oh-my-cpa)。
