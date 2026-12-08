/// 客户端全局规则片段：供用户在「客户端接入」页一键复制，贴进 AGENTS.md /
/// CLAUDE.md 等客户端规则文件，作为忽略 MCP server instructions 时的兜底。
///
/// 内容与网关 initialize 指令、`qingya__use_project` 工具描述保持同一套语义，
/// 因此不含章节编号，可原样粘贴进任意项目的规则文件。
const String kMCPAgentRulesBlock = r'''<!-- qingya begin -->
## qingya（轻芽）MCP 网关使用约定

本机 MCP 工具统一经 `qingya` 网关暴露，分「全局/本机服务」与「项目级服务」两层。

### 调用顺序

- 已暴露的工具直接调用：全局服务、本机服务，以及按当前工作目录自动挂载的项目服务，都会出现在 `qingya` 的工具列表里，命名格式为 `<服务名>__<工具名>`。
- 缺项目工具时，先看 `qingya__use_project` 描述里的 `<project_index>`，按当前工作目录找到对应 `project_id`，再二选一：
  1. 先 `qingya__use_project({"project": "<project_id>"})` 挂载，之后直接调用；客户端没刷新工具列表就用 `qingya__call_tool` 转发。
  2. 一步到位：`qingya__call_tool({"tool": "<服务名>__<工具名>", "arguments": {...}, "project": "<project_id>"})`，跨项目调用也用这条。
- 卸载项目：`qingya__use_project({"project": ""})` 回到仅全局服务状态。

### 避坑

- `qingya__call_tool` 的 `tool` 传网关暴露名（如 `fast-context__fast_context_search`），不要再加 `qingya_` 或 `mcp__` 前缀。
- 只看到 `qingya__use_project` 和 `qingya__call_tool` 时，多半是会话未挂载项目或客户端缓存了旧列表，不代表网关没配服务。
- 重连后报 `Tool ... not found`：先重新 `qingya__use_project` 挂载，或改用 `qingya__call_tool` 带 `project` 一步执行，不要拿旧名字反复重试。
<!-- qingya end -->''';
