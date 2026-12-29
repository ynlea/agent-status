# 一键安装与本机管理

轻量二进制安装（**不走 Docker**）。支持交互式菜单与非交互参数。

> 仓库需为 **Public**，并已发布 GitHub Release 资产后，远程一键命令才可用。  
> 开发联调可用 `--local-bin` 指向本机编译产物。

## 目录布局

| 平台 | 安装根目录 |
|------|------------|
| Linux | `~/.local/share/agent-status` |
| Windows | `%LOCALAPPDATA%\agent-status` |

子目录：`bin/`、`config/`、`data/`、`logs/`、`state/`（Windows pid）。

## 一次性配对快速接入（推荐，无外网/无代理可用）

在手机或桌面客户端「设备」页点击「添加设备」，可生成 **10 分钟一次性配对命令**（不含明文主密钥，安装脚本和二进制均由中心服务端缓存转发）：

- Linux：
  ```bash
  curl -fsSL 'https://<服务端地址>/api/v1/install.sh' | bash -s -- --server 'https://<服务端地址>' --pair-token '<一次性配对码>' --from-server
  ```
- Windows PowerShell：
  ```powershell
  $s='https://<服务端地址>'; irm "$s/api/v1/install.ps1" -OutFile "$env:TEMP\as-install.ps1"; & "$env:TEMP\as-install.ps1" -Server $s -PairToken '<一次性配对码>' -FromServer
  ```
- 也可直接用监测端二进制完成配对写配置：`agent-status-monitor -pair <令牌> -server <服务端地址> -config monitor.json`。

后续升级、禁用/启用指定代理渠道或全量重扫，均可直接在客户端「设备详情 → 监测端远程管理」一键下发，无需再次登录服务器操作。

## Linux

### 远程一键（发布后）

```bash
curl -fsSL https://raw.githubusercontent.com/ynlea/agent-status/main/scripts/install.sh | bash
```

### 本地脚本

```bash
chmod +x scripts/install.sh scripts/release-build.sh

# 开发：先编再装
./scripts/release-build.sh
./scripts/install.sh install --role all --key dev-secret \
  --server-url http://127.0.0.1:29125 --local-bin ./dist/release --yes
```

### 常用命令

```bash
./scripts/install.sh status --role all
./scripts/install.sh start|stop|restart --role server
./scripts/install.sh enable|disable --role monitor
./scripts/install.sh config get --role monitor
./scripts/install.sh config set --role monitor server_url=http://10.0.0.2:8080
./scripts/install.sh init-agents
./scripts/install.sh uninstall --role monitor          # 保留文件
./scripts/install.sh uninstall --role all --purge      # 删除安装目录
./scripts/install.sh rebuild-usage --role all          # 交互二次确认后重建用量
# 非交互（必须同时带确认开关，防止误删）：
./scripts/install.sh rebuild-usage --role all --yes --confirm-rebuild-usage
```

非交互安装：

```bash
./scripts/install.sh install --role server --key "$KEY" --addr :29125 --yes
./scripts/install.sh install --role monitor --server-url "http://127.0.0.1:29125" --key "$KEY" --yes
```

Linux 常驻：`systemctl --user` 单元  
`agent-status-server.service` / `agent-status-monitor.service`。

无图形登录时若开机不自启，可查阅 `loginctl enable-linger $USER`。

## Windows

### 远程一键（发布后）

```powershell
irm https://raw.githubusercontent.com/ynlea/agent-status/main/scripts/install.ps1 | iex
```

### 本地

```powershell
.\scripts\install.ps1 install -Role monitor -ServerUrl http://127.0.0.1:29125 -Key dev-secret -LocalBin .\dist\release -Yes
.\scripts\install.ps1 status -Role all
.\scripts\install.ps1 stop -Role monitor
.\scripts\install.ps1 start -Role monitor
.\scripts\install.ps1 enable -Role monitor
.\scripts\install.ps1 config get -Role monitor
.\scripts\install.ps1 init-agents
.\scripts\install.ps1 uninstall -Role all
.\scripts\install.ps1 rebuild-usage -Role all
# 非交互（必须同时带确认开关）：
.\scripts\install.ps1 rebuild-usage -Role all -Yes -ConfirmRebuildUsage
.\scripts\install.ps1 enable -Role monitor   # 重新注册无窗开机任务
```

Windows 常驻：进程 + 可选「登录时」计划任务（`AgentStatusServer` / `AgentStatusMonitor`），**不是** Windows Service。  
计划任务通过 **隐藏 PowerShell** 拉起进程（无前台黑窗）；日志在安装目录 `logs/`。若旧任务仍弹窗，执行一次 `enable` 覆盖。

### 重建用量

用量解析算法变更或历史数字虚高时，可用 `rebuild-usage`：

| 本机角色 | 动作 |
|----------|------|
| server | `DELETE FROM usage_events`（保留价表与其它表） |
| monitor | 删除用量游标文件，并重启监测端触发全盘重扫 |
| 两端都有 | 上述两步都做 |

依赖：清理服务端表需要本机 `sqlite3` 或 `python`/`python3`。  
交互会二次确认（第二次输入 `YES`）；非交互必须同时带 `--yes`/`-Yes` 与 `--confirm-rebuild-usage`/`-ConfirmRebuildUsage`。

## 监测端与 Agent 初始化

安装监测端后会探测：

- Claude Code：`claude` 在 PATH 或 `~/.claude` 存在 → 调用  
  `agent-status-monitor --init --claude --config <安装目录>/config/monitor.json`
- Codex：仅探测并保持 monitor 配置中的 file-watch，不改 Codex 全局配置

跳过初始化：`--no-init-agents` / `-NoInitAgents`。

### DeepSeek Harness（dsh，自动只读结构化日志）

监测端默认通过只读监听 `~/.dsh/sessions/**/session*.jsonl[.zstd]`（含 `DSH_HOME` 覆写目录及 Windows 桌面端默认目录）自动完成会话状态监测与用量采集，无需写入 `~/.dsh/settings.json` 或手动挂载插件。日志内自带轮次启停、等待审批、会话标题、子会话与多帧压缩用量记录，跨 Windows / Linux / macOS 与桌面端 / CLI 开箱即用。

### 多代理本地 Token 用量统计（自动探测，不依赖任务通知）

监测端默认只读扫描本机已安装的 26 个主流代理渠道日志，无需逐个安装通知钩子：

- 追加型日志：`claude`、`codex`、`pi`、`omp`（oh-my-pi）、`omo`（OmO / Senpi）、`antigravity`（Antigravity CLI / IDE）、`kimi`、`qwen`、`codebuddy`、`workbuddy`、`grok`（`logs/unified.jsonl`）、`zcode`（项目 JSONL）
- 整文件 / 压缩日志：`gemini`（Gemini CLI）、`dsh`（DeepSeek Harness `.jsonl` / `.jsonl.zstd`）、`copilot`（`session-state` / `otel`）、`cline`（VS Code 与 CLI v3）、`roo`（Roo Code）、`kilo`（Kilo Code）、`amp`（Amp）、`droid`（Factory Droid 累计增量）、`kiro`（Kiro CLI）、`grok`（`updates.jsonl`）
- 只读 SQLite：`opencode`（`opencode*.db` 与旧版 JSON）、`copilot`（`session-store.db`）、`openclaw`（`openclaw-agent.sqlite` 与历史 JSONL）、`hermes`（`state.db` 累计增量）、`kilo`（`kilo.db`）、`goose`（`sessions.db`）、`zed`（`threads.db`）、`kiro`（`data.sqlite3`）、`zcode`（`cli/db/db.sqlite`）

如需覆盖默认目录或关闭指定渠道，可在 `monitor.json` 中配置 `usage_dirs`（键为渠道标识）与 `usage_disabled_agents`。Windows 主机还支持自动探测 WSL 发行版内的 Linux 代理日志，可通过 `usage_wsl_mode` 或环境变量 `AGENT_STATUS_WSL_MODE` 控制策略（`both` 默认双扫 / `native-only` / `wsl-only` / `wsl-first` / `native-first`）。

### Codex 每步首字延时与 TPS（本地 OTLP 接收器）

Codex 的 rollout 只在回合末尾给出整回合的 `time_to_first_token_ms` 与 `duration_ms`。监测端现在会按 rollout 事件时间戳推算每一步的首字与耗时，因此多步回合（含工具调用）也能得到每步 TPS。

监测端同时内置本地 OTLP/HTTP JSON 接收器（默认监听 `127.0.0.1:4318`，落盘 `~/.agent-status/otel/codex.jsonl`，可用 `monitor.json` 的 `otel_receiver_enabled`、`otel_receiver_listen`、`otel_receiver_file` 调整）。在 Codex 配置里打开遥测后，每次请求的首字与耗时还会通过 OTel 日志补充回填：

```toml
[otel]
log_user_prompt = false

[otel.exporter.otlp-http]
endpoint = "http://127.0.0.1:4318/v1/logs"
protocol = "json"

[otel.metrics_exporter.otlp-http]
endpoint = "http://127.0.0.1:4318/v1/metrics"
protocol = "json"
```

监测端默认按服务端单机配置启动本地 MCP 网关，监听地址默认为 `127.0.0.1:18790`。只有在 `monitor.json` 中明确写入 `"mcp_enabled": false` 时才关闭网关；修改监听端口应在设备页的单机网关设置中完成，避免本地配置与服务端配置不一致。

## 多代理技能管理（CLI 与本地中央库）

监测端默认启用技能管理与远程 `skill_scan` 探测，只有在 `monitor.json` 中明确写入 `"skills_enabled": false` 时才关闭。监测端内置本地受管技能中央库，默认位于 `~/.qingya/skills/`（路径解析优先级：命令行 `-data-dir` > `monitor.json` 中的 `skills_data_dir` > 环境变量 `QINGYA_SKILLS_DIR` > `~/.qingya/skills`）：

- `store/`：本机权威技能目录树（含 `SKILL.md`、`scripts/`、`references/`、`assets/`）。
- `sync-envelope.json`：最近一次同步的期望状态离线缓存（`0600` 权限）。
- `ownership.json`：本机受管落盘与共享物理目录（如 `~/.agents/skills/`）引用计数账本。
- `snapshots/`：覆盖或回滚前自动生成的滚动快照（单机最多保留 10 份）。

分发严格采用 `merge` 单技能投影模式，绝不软链整个代理父目录；遇到同名未托管技能或本地改脏的受管副本（通过 `.agent-status-skill.json` 校验）默认拦截不覆盖（Fail-Closed）。

### `agent-status-monitor skill` 常用子命令

所有子命令均支持 `-config <path>`（默认读取 `AGENT_STATUS_MONITOR_CONFIG` 或 `monitor.json`）、`-data-dir <dir>` 与 `-json`：

```bash
# 查看本地中央库路径、同步版本、已检测代理与冲突汇总
agent-status-monitor skill status [-json]

# 只读扫描本机全部编码代理技能目录（含 SHA-256 去重分组与静态安全审计）
agent-status-monitor skill scan [-projects=true] [-no-orca] [-no-wsl] [-json]

# 拉取最新期望配置并收敛分发（加 -dry-run 仅只读预览变更计划）
agent-status-monitor skill sync [-dry-run] [-json]

# 列出本地中央库受管技能（可按作用域筛选：global | device_local | project）
agent-status-monitor skill list [-scope global|device_local|project] [-json]

# 查看、删除或裁剪本机滚动快照
agent-status-monitor skill snapshots [-client <client_id>] [-delete <snapshot_id>] [-prune <keep_latest>] [-json]

# 按快照 ID 安全回滚指定技能目录（回滚前自动保留 pre_restore 快照，可选 CAS 树哈希校验）
agent-status-monitor skill rollback -id <snapshot_id> [-expected-hash <tree_sha256>] [-json]
```

## 发布资产

### CI 自动发版（推荐）

推送符合 `v*` 的 tag 后，GitHub Actions（`.github/workflows/release.yml`）会：

1. **Go**：在 Ubuntu 上交叉编译 Linux/Windows 的 server、monitor  
2. **Flutter Android**：在 Ubuntu 上编译 `qingya-android-release.apk`  
3. **Flutter Windows**：在 `windows-latest` 上编译桌面端并打包 `qingya-windows-setup.exe`  
4. 汇总上传到同一 GitHub Release  

```bash
# 确保 main 已包含 scripts/、mobile/ 与 workflow
git tag v0.1.0
git push origin v0.1.0
# 在仓库 Actions / Releases 页面查看结果
```

说明：CI 正式发版使用仓库 Secrets 注入的 release keystore 为 Android APK 签名（`ANDROID_KEYSTORE_BASE64` 等）；本机开发联调可用默认 debug 签名。iOS 暂未纳入本 workflow（需要 macOS runner 与证书）。

### 本机手动

```bash
./scripts/release-build.sh
# 产物在 dist/release/，含 sha256sums.txt
gh release create v0.1.0 dist/release/* --generate-notes
```

资产名：

- `agent-status-server-linux-amd64` / `arm64`
- `agent-status-monitor-linux-amd64` / `arm64`
- `agent-status-server-windows-amd64.exe`
- `agent-status-monitor-windows-amd64.exe`
- `qingya-android-release.apk`
- `qingya-windows-setup.exe`（轻芽 Windows 桌面端安装包）
- `sha256sums.txt`（仅 Go 产物校验和；客户端安装包另附）

### 轻芽 Windows 桌面端

- 与 Android 共用 `mobile/pubspec.yaml` 版本号；同一 GitHub Release 挂两端产物。
- 应用内「检查更新」会匹配资产名 `qingya-windows-setup.exe`，下载后调起安装程序。
- 本机打包（需 Windows + Flutter + 可选 Inno Setup 6）：

```powershell
cd mobile
.\scripts\package_windows.ps1
```

- 关闭主窗口会缩到系统托盘，进程与灵动岛继续；仅托盘「退出」结束进程。
- **内置本机监测端**：Windows 安装包自动打包 `bin\agent-status-monitor.exe`；桌面端配置好服务连接后默认自动托管启动本机监测进程，并在首次启用时自动停用并清理旧的独立采集器任务（如 `AgentStatusMonitor` 计划任务或 Linux `systemd --user` 服务），可在「设置 → 本机内置监测端」查看状态、重启或开关。

## 与手动部署的关系

- Docker / `go run` 手动路径仍见 `docs/deploy.md`。
- 安装器只管理自己安装根目录下的二进制与配置，不会删除你手动放在仓库目录里的 `monitor.json`。
