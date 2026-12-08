import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import 'mcp_common_widgets.dart';

/// 工具别名/描述覆写（含工具名长度预算可视化）与单工具试跑面板（桌面支持抽屉内叠层下钻）。
Future<void> showMcpToolOverrideAndTestSheet(
  BuildContext context,
  WidgetRef ref, {
  required String machineId,
  required String serviceId,
  required String upstreamId,
  required MCPCatalogToolItem tool,
  required int toolNameBudget,
  List<MCPToolOverride> existingOverrides = const [],
}) {
  return showMcpDetailPanel<void>(
    context,
    title: tool.originalName,
    drawerWidth: 660,
    child: _McpToolOverrideAndTestBody(
      machineId: machineId,
      serviceId: serviceId,
      upstreamId: upstreamId,
      tool: tool,
      toolNameBudget: toolNameBudget,
      existingOverrides: existingOverrides,
    ),
  );
}

class _McpToolOverrideAndTestBody extends ConsumerStatefulWidget {
  const _McpToolOverrideAndTestBody({
    required this.machineId,
    required this.serviceId,
    required this.upstreamId,
    required this.tool,
    required this.toolNameBudget,
    required this.existingOverrides,
  });

  final String machineId;
  final String serviceId;
  final String upstreamId;
  final MCPCatalogToolItem tool;
  final int toolNameBudget;
  final List<MCPToolOverride> existingOverrides;

  @override
  ConsumerState<_McpToolOverrideAndTestBody> createState() =>
      _McpToolOverrideAndTestBodyState();
}

class _McpToolOverrideAndTestBodyState
    extends ConsumerState<_McpToolOverrideAndTestBody> {
  String _scopeType = kMCPOverrideScopeDefault;
  String _scopeClient = kMCPPresetClientIds.first;
  late final TextEditingController _aliasCtrl;
  late final TextEditingController _descCtrl;
  final _argsCtrl = TextEditingController(text: '{}');
  bool _dryRun = false;
  bool _savingOverride = false;
  bool _testing = false;
  MCPToolTestResult? _testResult;
  String? _statusMsg;

  @override
  void initState() {
    super.initState();
    _aliasCtrl = TextEditingController(text: widget.tool.aliasSuffix);
    _descCtrl = TextEditingController(text: widget.tool.effectiveDescription);
    _loadExistingForScope();
  }

  @override
  void dispose() {
    _aliasCtrl.dispose();
    _descCtrl.dispose();
    _argsCtrl.dispose();
    super.dispose();
  }

  MCPToolOverride? _findOverride(String scopeType, String scopeId) {
    final live = ref.read(mcpGatewayRepositoryProvider).config?.toolOverrides ??
        widget.existingOverrides;
    for (final o in live) {
      if (o.serviceId == widget.serviceId &&
          o.originalToolName == widget.tool.originalName &&
          o.scopeType == scopeType &&
          o.scopeId == scopeId) {
        return o;
      }
    }
    return null;
  }

  void _loadExistingForScope() {
    final sid = _scopeType == kMCPOverrideScopeClient ? _scopeClient : '';
    final found = _findOverride(_scopeType, sid);
    if (found != null) {
      _aliasCtrl.text = found.aliasSuffix;
      _descCtrl.text = found.description;
    } else if (_scopeType == kMCPOverrideScopeDefault) {
      _aliasCtrl.text = widget.tool.aliasSuffix;
      _descCtrl.text = widget.tool.effectiveDescription;
    } else {
      _aliasCtrl.text = '';
      _descCtrl.text = '';
    }
  }

  String get _previewExposedName {
    final suffix = _aliasCtrl.text.trim().isNotEmpty
        ? _aliasCtrl.text.trim()
        : widget.tool.originalName;
    return '${widget.upstreamId}__$suffix';
  }

  Future<void> _saveOverride() async {
    setState(() {
      _savingOverride = true;
      _statusMsg = null;
    });
    try {
      final sid = _scopeType == kMCPOverrideScopeClient ? _scopeClient : '';
      await ref.read(mcpGatewayRepositoryProvider.notifier).upsertToolOverride(
            MCPToolOverride(
              serviceId: widget.serviceId,
              originalToolName: widget.tool.originalName,
              scopeType: _scopeType,
              scopeId: sid,
              aliasSuffix: _aliasCtrl.text.trim(),
              description: _descCtrl.text.trim(),
            ),
          );
      if (!mounted) return;
      setState(() {
        _savingOverride = false;
        _statusMsg = '工具覆写已保存，配置版本已自动推进';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _savingOverride = false;
        _statusMsg = '保存失败：$e';
      });
    }
  }

  Future<void> _resetOverride() async {
    final sid = _scopeType == kMCPOverrideScopeClient ? _scopeClient : '';
    setState(() => _savingOverride = true);
    try {
      await ref.read(mcpGatewayRepositoryProvider.notifier).deleteToolOverride(
            MCPToolOverride(
              serviceId: widget.serviceId,
              originalToolName: widget.tool.originalName,
              scopeType: _scopeType,
              scopeId: sid,
            ),
          );
      if (!mounted) return;
      setState(() {
        _savingOverride = false;
        _aliasCtrl.text = '';
        _descCtrl.text = widget.tool.description;
        _statusMsg = '已恢复上游原始工具名与描述';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _savingOverride = false;
        _statusMsg = '重置失败：$e';
      });
    }
  }

  Future<void> _runToolTest() async {
    dynamic parsedArgs;
    final raw = _argsCtrl.text.trim();
    if (raw.isNotEmpty) {
      try {
        parsedArgs = jsonDecode(raw);
      } catch (e) {
        setState(() => _statusMsg = '试跑参数 JSON 无效：$e');
        return;
      }
    }
    setState(() {
      _testing = true;
      _testResult = null;
      _statusMsg = null;
    });
    try {
      final res = await ref.read(mcpGatewayRepositoryProvider.notifier).testTool(
            machineId: widget.machineId,
            serviceId: widget.serviceId,
            toolName: widget.tool.originalName,
            arguments: parsedArgs,
            clientKind:
                _scopeType == kMCPOverrideScopeClient ? _scopeClient : '',
            dryRun: _dryRun,
          );
      if (!mounted) return;
      setState(() {
        _testing = false;
        _testResult = res;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _testing = false;
        _statusMsg = '试跑失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final exposed = _previewExposedName;
    final budget = widget.toolNameBudget.clamp(16, 64);
    final overBudget = exposed.length > budget;
    final ratio = (exposed.length / budget).clamp(0.0, 1.0);

    return Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.tool.originalName,
                      style: qingyaMonoStyle(
                        size: 14.5,
                        weight: FontWeight.w600,
                        color: c.textPrimary,
                        tabular: false,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${widget.serviceId} · 估算 ${widget.tool.estimatedTokens} tok'
                      '${widget.tool.savedTokens > 0 ? '（已省 ${widget.tool.savedTokens} tok）' : ''}',
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: () {
                  final drawer = QingyaDrawerStack.maybeOf(context);
                  if (drawer != null) {
                    drawer.pop();
                  } else {
                    Navigator.of(context).pop();
                  }
                },
                icon: const Icon(Icons.close_rounded, size: 19),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              // 暴露名称长度预算指示
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  border: Border.all(
                    color: overBudget
                        ? c.working.withValues(alpha: 0.4)
                        : c.hairline,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '暴露工具名与长度预算',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${exposed.length} / $budget 字符${overBudget ? '（超出将自动截断）' : ''}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: overBudget ? c.working : c.done,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      exposed,
                      style: qingyaMonoStyle(
                        size: 12,
                        color: c.textPrimary,
                        tabular: false,
                      ),
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      child: LinearProgressIndicator(
                        value: ratio,
                        minHeight: 4,
                        backgroundColor: c.card,
                        valueColor: AlwaysStoppedAnimation<Color>(
                          overBudget ? c.working : c.done,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              if (!desktopEdit)
                const McpDesktopOnlyHintCard(
                  compact: true,
                  subtitle: '工具别名、精简描述覆写与单工具试跑请在轻芽桌面端操作。',
                )
              else ...[
                Text(
                  '别名与精简描述覆写',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<String>(
                        isExpanded: true,
                        initialValue: _scopeType,
                        decoration: const InputDecoration(labelText: '覆写层级'),
                        items: const [
                          DropdownMenuItem(
                            value: kMCPOverrideScopeDefault,
                            child: Text('全局默认'),
                          ),
                          DropdownMenuItem(
                            value: kMCPOverrideScopeClient,
                            child: Text('指定客户端优先'),
                          ),
                        ],
                        onChanged: (v) {
                          if (v == null) return;
                          setState(() {
                            _scopeType = v;
                            _loadExistingForScope();
                          });
                        },
                      ),
                    ),
                    if (_scopeType == kMCPOverrideScopeClient) ...[
                      const SizedBox(width: 12),
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          isExpanded: true,
                          initialValue: _scopeClient,
                          decoration: const InputDecoration(labelText: '目标客户端'),
                          items: [
                            for (final id in kMCPPresetClientIds)
                              DropdownMenuItem(
                                value: id,
                                child: Text(mcpClientDisplayName(id)),
                              ),
                          ],
                          onChanged: (v) {
                            if (v == null) return;
                            setState(() {
                              _scopeClient = v;
                              _loadExistingForScope();
                            });
                          },
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _aliasCtrl,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: '别名后缀（替代 ${widget.tool.originalName}）',
                    hintText: '留空使用原名',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _descCtrl,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: '精简工具描述（缩短描述可直接降低提示词 Token 占用）',
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    McpSoftActionButton(
                      label: '恢复默认',
                      compact: true,
                      onTap: _savingOverride ? null : _resetOverride,
                    ),
                    const SizedBox(width: 8),
                    McpSoftActionButton(
                      label: _savingOverride ? '保存中…' : '保存覆写',
                      primary: true,
                      compact: true,
                      loading: _savingOverride,
                      onTap: _savingOverride ? null : _saveOverride,
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                Divider(height: 1, color: c.divider),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Text(
                      '单工具试跑',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '仅校验路由',
                          style: TextStyle(fontSize: 12, color: c.textSecondary),
                        ),
                        Switch(
                          value: _dryRun,
                          onChanged: (v) => setState(() => _dryRun = v),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _argsCtrl,
                  maxLines: 4,
                  style: qingyaMonoStyle(size: 12, color: c.textPrimary),
                  decoration: const InputDecoration(
                    labelText: '调用参数 JSON',
                    hintText: '{"query": "example"}',
                  ),
                ),
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerRight,
                  child: McpSoftActionButton(
                    label: _testing ? '执行中…' : (_dryRun ? '校验路由' : '执行试跑'),
                    icon: Icons.play_arrow_rounded,
                    primary: true,
                    compact: true,
                    loading: _testing,
                    onTap: _testing ? null : _runToolTest,
                  ),
                ),
              ],
              if (_statusMsg != null) ...[
                const SizedBox(height: 12),
                Text(
                  _statusMsg!,
                  style: TextStyle(fontSize: 12, color: c.primary),
                ),
              ],
              if (_testResult != null) ...[
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: _testResult!.ok && !_testResult!.isError
                        ? c.doneSoft
                        : c.confirmSoft,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${_testResult!.ok && !_testResult!.isError ? '执行成功' : '执行异常'}'
                        '${_testResult!.dryRun ? ' (Dry-Run)' : ''}'
                        ' · ${formatDurationMs(_testResult!.durationMs)}',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: _testResult!.ok && !_testResult!.isError
                              ? c.done
                              : c.confirm,
                        ),
                      ),
                      if (_testResult!.error.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          _testResult!.error,
                          style: TextStyle(fontSize: 12, color: c.confirm),
                        ),
                      ],
                      for (final b in _testResult!.content)
                        if (b.text.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          SelectableText(
                            b.text,
                            style: qingyaMonoStyle(
                              size: 11.5,
                              color: c.textPrimary,
                              tabular: false,
                            ),
                          ),
                        ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        ],
      ),
    );
  }
}
