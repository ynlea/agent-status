# 变更集（Changesets）

每次用户可见的功能新增、行为调整或问题修复，都在 `.changeset/` 下新增一个小文件（参考 Arke 的 changeset 规范），用于统一生成 `CHANGELOG.md`、客户端内置历史更新日志以及 GitHub Release 正文。

## 快速创建

在仓库 `backend/` 目录下运行：

```bash
cargo xtask change minor "调用记录新增思考等级列" --area usage --issues 123
cargo xtask change patch "修复价表同步卡死问题" --area usage
cargo xtask change minor "侧边栏额度入口移至用量页顶栏" --area usage --behavior
cargo xtask change minor "应用内支持查看历史更新日志" --area updates --highlight 1 --title "历史更新日志"
```

## 字段规范

- `default`：`patch`（修复）、`minor`（新增）或 `major`（破坏性变更）。
- `area`：所属模块分区，必须是以下之一：

| `area` | 标题 | 适用范围 |
| --- | --- | --- |
| `monitoring` | 监控与会话 | 总览、会话、设备、实时同步 |
| `usage` | 用量与调用记录 | 用量分析、调用记录、定价与速度 |
| `workspace` | 工作区装配 | 代理装配、MCP 服务、SKILL 库、项目覆写 |
| `updates` | 设置与更新 | 设置、自动检查、更新日志、自更新 |
| `collector` | 采集端与兼容性 | 26 个代理采集、跨平台支持、安装脚本 |

- `behavior: true`：标记“用起来不一样的地方”，会单独置顶显示。
- `highlight: 1..4`：标记重点亮点卡片（正文首行用 `# 标题` 开头，次行为一句话说明）。
- `issues: [12, 34]`：可选关联问题编号，**不要**把 `#12` 写进正文句子里。

## 发布流程

```bash
# 1. 校验所有变更集并查看预计版本号
cargo xtask status

# 2. 消费变更集、递增 Cargo.toml 与 pubspec.yaml 版本号、更新并同步 CHANGELOG.md
cargo xtask version

# 3. 刷新 Cargo.lock 并校验编译
cargo check --workspace

# 4. 提交并推送标签（发布流水线会自动校验版本一致性并复用 CHANGELOG.md）
git tag -a vX.Y.Z -m "vX.Y.Z"
git push origin main vX.Y.Z
```
