# 轻芽（Qingya）Flutter 客户端

跨平台编码 Agent 状态监控与用量可观测客户端，覆盖 **Windows 桌面端**、**Android 移动端** 与 **Web 预览容器**；自适应布局支持浅色 / 深色双主题，界面预览见仓库根目录 `README.md`（`docs/images/readme/`）。

## 核心功能

- **总览与实时会话**：今日核心指标、趋势曲线、26 代理实时状态与全量历史会话检索
- **用量分析与调用记录**：多周期趋势、24 周热力图、7×24 工作节律、词元构成、多维排行与准实时调用明细
- **订阅额度与设备运维**：15 渠道订阅窗口余量与倒计时预警、一次性配对接入、远程升级与渠道启停
- **桌面端增强**：可折叠侧栏、`Ctrl+K` 命令面板、自定义标题栏、系统托盘、桌面灵动岛与自动托管内置 `agent-status-monitor.exe`

## 运行

```bash
export PATH="$HOME/flutter/bin:$PATH"
cd mobile
flutter pub get
flutter run
```

### Windows 桌面

```powershell
cd mobile
flutter config --enable-windows-desktop
flutter pub get
# 建议关闭 Impeller 保持 Windows 字体清晰度（发版默认已关闭）
flutter run -d windows --no-enable-impeller
# Release 构建 + 安装包（Inno Setup 6）
.\scripts\package_windows.ps1
```

- 字体：打包 `Inter` / `JetBrainsMono` 搭配系统 `Microsoft YaHei UI`。
- 更新资产：`qingya-windows-setup.exe`（与 Android 共用 `pubspec.yaml` 版本号），优先走私有服务端本地软件源，失败时回退 GitHub Releases。
- 关闭主窗口默认缩到系统托盘，灵动岛与内置监测端保持运行；仅托盘「退出」结束进程。

### Web 预览容器

```bash
docker build -f mobile/Dockerfile.web -t qingya-web-preview ./mobile
docker run -d -p 18080:8080 \
  -e PREVIEW_SERVER_URL="https://<你的服务端地址>" \
  -e PREVIEW_API_KEY="<你的密钥>" \
  qingya-web-preview
```

### 本地联调（Mock / 演示模式）

首次进入可点 **「先用演示数据看看」** 离线预览界面，或连接本地内存态 Mock 服务：

```bash
# 仓库根目录
go run ./cmd/mock -addr :8080 -key dev-secret
# 客户端填写：http://<主机IP>:8080 + dev-secret
```

## 目录结构

- `lib/theme` — 深浅双主题色板与圆角/字体规范
- `lib/domain` — 数据模型、26 代理元数据与格式化器
- `lib/data` — REST / WebSocket 客户端、缓存仓库、更新服务与桌面端桥接
- `lib/ui` — 自适应壳层、页面、图表组件与桌面灵动岛
