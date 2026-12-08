import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';
import 'mcp_tool_override_sheet.dart';

/// 单个服务的综合详情抽屉：把工具列表与试跑、本机覆写、运行日志收口到一处，主列表保持清爽。
Future<void> showMcpServiceDetailSheet(
  BuildContext context, {
  required String machineId,
  required String machineName,
  required String serviceId,
  required String upstreamId,
  required bool isLocalOnly,
  required bool machineOnline,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 680,
    mobileHeightFactor: 0.90,
    expandMobileHeight: true,
    builder: (ctx) => _McpServiceDetailBody(
      machineId: machineId,
      machineName: machineName,
      serviceId: serviceId,
      upstreamId: upstreamId,
      isLocalOnly: isLocalOnly,
      machineOnline: machineOnline,
    ),
  );
}

class _McpServiceDetailBody extends ConsumerStatefulWidget {
  const _McpServiceDetailBody({
    required this.machineId,
    required this.machineName,
    required this.serviceId,
    required this.upstreamId,
    required this.isLocalOnly,
    required this.machineOnline,
  });

  final String machineId;
  final String machineName;
  final String serviceId;
  final String upstreamId;
  final bool isLocalOnly;
  final bool machineOnline;

  @override
  ConsumerState<_McpServiceDetailBody> createState() =>
      _McpServiceDetailBodyState();
}

class _McpServiceDetailBodyState extends ConsumerState<_McpServiceDetailBody> {
  int _section = 0; // 0 工具, 1 本机覆写, 2 日志
  String _toolQuery = '';
  bool _testing = false;
  MCPUpstreamTestResult? _testResult;
  bool _logsLoading = false;
  MCPServiceLogsResult? _logs;
  String? _logsError;

  Future<void> _runTest() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final res = await ref
        .read(mcpGatewayRepositoryProvider.notifier)
        .testUpstream(widget.machineId, widget.serviceId);
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = res;
    });
  }

  Future<void> _loadLogs() async {
    setState(() {
      _logsLoading = true;
      _logsError = null;
    });
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .getServiceLogs(widget.machineId, widget.serviceId);
      if (mounted) setState(() => _logs = res);
    } catch (e) {
      if (mounted) setState(() => _logsError = '$e');
    } finally {
      if (mounted) setState(() => _logsLoading = false);
    }
  }

  Future<void> _clearLogs() async {
    try {
      await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .clearServiceLogs(widget.machineId, widget.serviceId);
      await _loadLogs();
    } catch (e) {
      if (mounted) setState(() => _logsError = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final detail = mcpState.detailFor(widget.machineId);

    MCPUpstreamTemplate? tpl;
    if (widget.isLocalOnly) {
      for (final u in detail?.override.localUpstreams ?? const <MCPUpstreamTemplate>[]) {
        if (u.id == widget.upstreamId) {
          tpl = u;
          break;
        }
      }
    } else {
      for (final u in mcpState.config?.upstreams ?? const <MCPUpstreamTemplate>[]) {
        if (u.id == widget.upstreamId) {
          tpl = u;
          break;
        }
      }
    }

    MCPUpstreamRuntime? runtime;
    for (final r in detail?.upstreams ?? const <MCPUpstreamRuntime>[]) {
      if (r.serviceId == widget.serviceId || r.upstreamId == widget.upstreamId) {
        runtime = r;
        break;
      }
    }

    final existingOverride = detail?.override.upstreamOverrides[widget.serviceId];
    final title = (tpl?.title.trim().isNotEmpty == true)
        ? tpl!.title.trim()
        : (runtime?.displayTitle ?? widget.upstreamId);
    final tools = runtime?.tools ?? const <MCPCatalogToolItem>[];
    final filteredTools = _toolQuery.trim().isEmpty
        ? tools
        : tools
            .where((t) =>
                t.originalName.toLowerCase().contains(_toolQuery.trim().toLowerCase()) ||
                t.effectiveName.toLowerCase().contains(_toolQuery.trim().toLowerCase()) ||
                t.effectiveDescription.toLowerCase().contains(_toolQuery.trim().toLowerCase()) ||
                t.description.toLowerCase().contains(_toolQuery.trim().toLowerCase()))
            .toList();

    final stateLabel = runtime != null
        ? mcpLifecycleStateLabel(runtime.status)
        : ((tpl?.enabled ?? true) ? '已启用' : '已停用');
    final dotColor = runtime == null
        ? ((tpl?.enabled ?? true) ? c.done : c.offline)
        : switch (runtime.status) {
            kMCPLifecycleRunning => c.done,
            kMCPLifecycleSleeping || kMCPLifecycleStarting => c.working,
            kMCPLifecycleFailed => c.confirm,
            _ => c.offline,
          };

    final canWake = widget.machineOnline &&
        runtime != null &&
        runtime.supportsLifecycle &&
        (runtime.status == kMCPLifecycleSleeping ||
            runtime.status == kMCPLifecycleStopped);
    final canSleep = widget.machineOnline &&
        runtime != null &&
        runtime.supportsLifecycle &&
        runtime.status == kMCPLifecycleRunning;

    final sectionOptions = <(int, String)>[
      (0, '工具 (${tools.length})'),
      if (!widget.isLocalOnly) (1, '本机覆写'),
      (2, '日志'),
    ];
    final activeSection = sectionOptions.any((o) => o.$1 == _section)
        ? _section
        : sectionOptions.first.$1;

    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶部标题与状态
            Row(
              children: [
                McpStatusDot(color: dotColor, size: 9),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          widget.isLocalOnly
                              ? '仅 ${widget.machineName} 本机'
                              : '全设备共享',
                          stateLabel,
                          if (runtime != null && runtime.memoryBytes > 0)
                            formatMemoryBytes(runtime.memoryBytes),
                          if (runtime != null && runtime.estimatedTokens > 0)
                            '~${formatTokens(runtime.estimatedTokens)} 词元',
                        ].join(' · '),
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 19),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // 简洁操作栏
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (widget.machineOnline)
                  FilledButton.tonalIcon(
                    onPressed: _testing ? null : () => unawaited(_runTest()),
                    icon: _testing
                        ? const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.bolt_rounded, size: 15),
                    label: const Text('测试连接', style: TextStyle(fontSize: 12)),
                  ),
                if (canWake)
                  FilledButton.tonalIcon(
                    onPressed: () => unawaited(
                      repo.wakeService(widget.machineId, widget.serviceId),
                    ),
                    icon: const Icon(Icons.play_arrow_rounded, size: 16),
                    label: const Text('唤醒', style: TextStyle(fontSize: 12)),
                  ),
                if (canSleep)
                  FilledButton.tonalIcon(
                    onPressed: () => unawaited(
                      repo.sleepService(widget.machineId, widget.serviceId),
                    ),
                    icon: const Icon(Icons.bedtime_outlined, size: 15),
                    label: const Text('休眠', style: TextStyle(fontSize: 12)),
                  ),
                if (desktopEdit && tpl != null)
                  OutlinedButton.icon(
                    onPressed: () async {
                      final edited = await showMcpUpstreamEditorSheet(
                        context,
                        initial: tpl,
                        scope: widget.isLocalOnly ? '' : kMCPScopeGlobal,
                        sheetTitle: '编辑服务 · $title',
                      );
                      if (edited == null) return;
                      if (widget.isLocalOnly && detail != null) {
                        final list = [
                          for (final item in detail.override.localUpstreams)
                            item.id == edited.id ? edited : item,
                        ];
                        await repo.upsertDeviceOverride(
                          MCPDeviceOverride(
                            machineId: detail.override.machineId,
                            enabled: detail.override.enabled,
                            listenHost: detail.override.listenHost,
                            listenPort: detail.override.listenPort,
                            serverKey: detail.override.serverKey,
                            projectRoots: detail.override.projectRoots,
                            upstreamOverrides: detail.override.upstreamOverrides,
                            localUpstreams: list,
                          ),
                        );
                      } else {
                        await repo.upsertGlobalUpstream(edited);
                      }
                    },
                    icon: const Icon(Icons.edit_outlined, size: 15),
                    label: const Text('编辑配置', style: TextStyle(fontSize: 12)),
                  ),
                if (desktopEdit && tpl != null)
                  TextButton.icon(
                    onPressed: () async {
                      if (widget.isLocalOnly && detail != null) {
                        final next = detail.override.localUpstreams
                            .where((u) => u.id != tpl!.id)
                            .toList();
                        await repo.upsertDeviceOverride(
                          MCPDeviceOverride(
                            machineId: detail.override.machineId,
                            enabled: detail.override.enabled,
                            listenHost: detail.override.listenHost,
                            listenPort: detail.override.listenPort,
                            serverKey: detail.override.serverKey,
                            projectRoots: detail.override.projectRoots,
                            upstreamOverrides: detail.override.upstreamOverrides,
                            localUpstreams: next,
                          ),
                        );
                      } else {
                        await repo.deleteGlobalUpstream(tpl!.id);
                      }
                      if (context.mounted) Navigator.of(context).pop();
                    },
                    style: TextButton.styleFrom(foregroundColor: c.confirm),
                    icon: const Icon(Icons.delete_outline_rounded, size: 16),
                    label: const Text('删除', style: TextStyle(fontSize: 12)),
                  ),
              ],
            ),

            if (_testResult != null) ...[
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: _testResult!.ok ? c.doneSoft : c.confirmSoft,
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                ),
                child: Text(
                  _testResult!.ok
                      ? '连接正常 · 发现 ${_testResult!.toolCount} 个工具 · 耗时 ${formatDurationMs(_testResult!.durationMs)}'
                      : '连接失败：${_testResult!.error}',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: _testResult!.ok ? c.done : c.confirm,
                  ),
                ),
              ),
            ],

            if (runtime?.lastError.isNotEmpty == true) ...[
              const SizedBox(height: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: c.confirmSoft,
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                ),
                child: Text(
                  runtime!.lastError,
                  style: TextStyle(fontSize: 12, color: c.confirm),
                ),
              ),
            ],

            const SizedBox(height: 14),
            SegmentedToggle<int>(
              compact: true,
              value: activeSection,
              options: sectionOptions,
              onChanged: (idx) {
                setState(() => _section = idx);
                if (idx == 2 && _logs == null && !_logsLoading) {
                  unawaited(_loadLogs());
                }
              },
            ),
            const SizedBox(height: 12),

            // 内部区域内容
            Expanded(
              child: switch (activeSection) {
                1 => _buildOverrideSection(
                    context,
                    c,
                    desktopEdit,
                    mcpState,
                    detail,
                    existingOverride,
                  ),
                2 => _buildLogsSection(c),
                _ => _buildToolsSection(
                    context,
                    c,
                    mcpState,
                    filteredTools,
                    tools.length,
                  ),
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildToolsSection(
    BuildContext context,
    QingyaPalette c,
    McpGatewayState mcpState,
    List<MCPCatalogToolItem> filteredTools,
    int totalTools,
  ) {
    if (totalTools == 0) {
      return Center(
        child: Text(
          widget.machineOnline
              ? '暂未加载到工具目录，可点上方「测试连接」拉取工具列表。'
              : '设备离线，上线同步后将展示该服务提供的工具。',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13, color: c.textTertiary),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (totalTools > 4) ...[
          TextField(
            decoration: const InputDecoration(
              isDense: true,
              prefixIcon: Icon(Icons.search_rounded, size: 17),
              hintText: '搜索工具名或用途…',
            ),
            onChanged: (v) => setState(() => _toolQuery = v),
          ),
          const SizedBox(height: 10),
        ],
        Expanded(
          child: ListView.separated(
            itemCount: filteredTools.length,
            separatorBuilder: (_, __) => Divider(height: 1, color: c.divider),
            itemBuilder: (ctx, i) {
              final tool = filteredTools[i];
              return InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                onTap: () => unawaited(
                  showMcpToolOverrideAndTestSheet(
                    context,
                    ref,
                    machineId: widget.machineId,
                    serviceId: widget.serviceId,
                    upstreamId: widget.upstreamId,
                    tool: tool,
                    toolNameBudget: mcpState.settings.toolNameBudget,
                    existingOverrides:
                        mcpState.config?.toolOverrides ?? const [],
                  ),
                ),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    tool.effectiveName.isNotEmpty
                                        ? tool.effectiveName
                                        : tool.originalName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: qingyaMonoStyle(
                                      size: 12.5,
                                      weight: FontWeight.w600,
                                      color: (!tool.allowed || tool.projectDisabled)
                                          ? c.textTertiary
                                          : c.textPrimary,
                                      tabular: false,
                                    ),
                                  ),
                                ),
                                if (tool.overrideSource.isNotEmpty &&
                                    tool.overrideSource !=
                                        kMCPOverrideSourceUpstream) ...[
                                  const SizedBox(width: 6),
                                  Text(
                                    '已自定义',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: c.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            if ((tool.effectiveDescription.isNotEmpty
                                    ? tool.effectiveDescription
                                    : tool.description)
                                .trim()
                                .isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(
                                tool.effectiveDescription.isNotEmpty
                                    ? tool.effectiveDescription
                                    : tool.description,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.textSecondary,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: c.textTertiary,
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildOverrideSection(
    BuildContext context,
    QingyaPalette c,
    bool desktopEdit,
    McpGatewayState mcpState,
    MCPMachineDetailResponse? detail,
    MCPUpstreamOverride? existingOverride,
  ) {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    if (!desktopEdit) {
      return const Center(
        child: McpDesktopOnlyHintCard(
          compact: true,
          subtitle: '修改该服务在这台电脑上的专属路径、命令或环境变量，请在桌面端操作。',
        ),
      );
    }

    return ListView(
      children: [
        Text(
          '默认继承全局配置；如果 ${widget.machineName} 的安装路径、启动命令或环境变量不同，可在这里单独覆写。',
          style: TextStyle(fontSize: 12.5, color: c.textSecondary),
        ),
        const SizedBox(height: 12),
        if (existingOverride == null)
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '当前完全跟随全局配置，无单机覆写',
                    style: TextStyle(fontSize: 13, color: c.textSecondary),
                  ),
                ),
                FilledButton.tonal(
                  onPressed: detail == null
                      ? null
                      : () async {
                          final res = await showMcpUpstreamOverrideEditorSheet(
                            context,
                            machineName: widget.machineName,
                            baseTemplates:
                                mcpState.config?.upstreams ?? const [],
                            existingOverrides: detail.override.upstreamOverrides,
                            initialServiceId: widget.serviceId,
                          );
                          if (res == null) return;
                          final nextMap = Map<String, MCPUpstreamOverride>.from(
                            detail.override.upstreamOverrides,
                          );
                          if (res.override == null) {
                            nextMap.remove(res.serviceId);
                          } else {
                            nextMap[res.serviceId] = res.override!;
                          }
                          await repo.upsertDeviceOverride(
                            MCPDeviceOverride(
                              machineId: detail.override.machineId,
                              enabled: detail.override.enabled,
                              listenHost: detail.override.listenHost,
                              listenPort: detail.override.listenPort,
                              serverKey: detail.override.serverKey,
                              projectRoots: detail.override.projectRoots,
                              upstreamOverrides: nextMap,
                              localUpstreams: detail.override.localUpstreams,
                            ),
                          );
                        },
                  child: const Text('设置本机覆写', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          )
        else
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.primary.withValues(alpha: 0.3)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (existingOverride.enabled != null)
                  _kv(c, '本机开关', existingOverride.enabled! ? '开启' : '关闭'),
                if ((existingOverride.command ?? '').isNotEmpty)
                  _kv(
                    c,
                    '启动命令',
                    '${existingOverride.command ?? ''} ${(existingOverride.args ?? const []).join(' ')}'.trim(),
                    mono: true,
                  ),
                if ((existingOverride.cwd ?? '').isNotEmpty)
                  _kv(c, '工作目录', existingOverride.cwd!, mono: true),
                if ((existingOverride.url ?? '').isNotEmpty)
                  _kv(c, '服务地址', existingOverride.url!, mono: true),
                if (existingOverride.env.isNotEmpty)
                  _kv(c, '环境变量', '${existingOverride.env.length} 项'),
                const SizedBox(height: 10),
                Row(
                  children: [
                    FilledButton.tonal(
                      onPressed: detail == null
                          ? null
                          : () async {
                              final res =
                                  await showMcpUpstreamOverrideEditorSheet(
                                context,
                                machineName: widget.machineName,
                                baseTemplates:
                                    mcpState.config?.upstreams ??
                                        const [],
                                existingOverrides:
                                    detail.override.upstreamOverrides,
                                initialServiceId: widget.serviceId,
                              );
                              if (res == null) return;
                              final nextMap =
                                  Map<String, MCPUpstreamOverride>.from(
                                detail.override.upstreamOverrides,
                              );
                              if (res.override == null) {
                                nextMap.remove(res.serviceId);
                              } else {
                                nextMap[res.serviceId] = res.override!;
                              }
                              await repo.upsertDeviceOverride(
                                MCPDeviceOverride(
                                  machineId: detail.override.machineId,
                                  enabled: detail.override.enabled,
                                  listenHost: detail.override.listenHost,
                                  listenPort: detail.override.listenPort,
                                  serverKey: detail.override.serverKey,
                                  projectRoots: detail.override.projectRoots,
                                  upstreamOverrides: nextMap,
                                  localUpstreams:
                                      detail.override.localUpstreams,
                                ),
                              );
                            },
                      child: const Text('编辑覆写', style: TextStyle(fontSize: 12)),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: detail == null
                          ? null
                          : () async {
                              final nextMap =
                                  Map<String, MCPUpstreamOverride>.from(
                                detail.override.upstreamOverrides,
                              )..remove(widget.serviceId);
                              await repo.upsertDeviceOverride(
                                MCPDeviceOverride(
                                  machineId: detail.override.machineId,
                                  enabled: detail.override.enabled,
                                  listenHost: detail.override.listenHost,
                                  listenPort: detail.override.listenPort,
                                  serverKey: detail.override.serverKey,
                                  projectRoots: detail.override.projectRoots,
                                  upstreamOverrides: nextMap,
                                  localUpstreams:
                                      detail.override.localUpstreams,
                                ),
                              );
                            },
                      child:
                          const Text('恢复跟随全局', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _kv(QingyaPalette c, String k, String v, {bool mono = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(k, style: TextStyle(fontSize: 12, color: c.textTertiary)),
          ),
          Expanded(
            child: Text(
              v,
              style: mono
                  ? qingyaMonoStyle(size: 12, color: c.textPrimary, tabular: false)
                  : TextStyle(fontSize: 12.5, color: c.textPrimary),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLogsSection(QingyaPalette c) {
    if (!widget.machineOnline) {
      return Center(
        child: Text(
          '设备离线，无法拉取实时运行日志。',
          style: TextStyle(fontSize: 13, color: c.textTertiary),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '本机运行日志（敏感内容已自动脱敏）',
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
            const Spacer(),
            TextButton(
              onPressed: _logsLoading ? null : () => unawaited(_loadLogs()),
              child: const Text('刷新', style: TextStyle(fontSize: 12)),
            ),
            TextButton(
              onPressed: _logsLoading ? null : () => unawaited(_clearLogs()),
              child: const Text('清空', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        if (_logsError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              _logsError!,
              style: TextStyle(fontSize: 12, color: c.confirm),
            ),
          ),
        Expanded(
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
            ),
            child: _logsLoading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : (_logs == null || _logs!.entries.isEmpty)
                    ? Center(
                        child: Text(
                          '暂无日志记录',
                          style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                        ),
                      )
                    : ListView.builder(
                        itemCount: _logs!.entries.length,
                        itemBuilder: (ctx, i) {
                          final entry = _logs!.entries[i];
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: SelectableText(
                              entry.line,
                              style: qingyaMonoStyle(
                                size: 11.5,
                                color: entry.stream == 'stderr'
                                    ? c.confirm
                                    : c.textPrimary,
                                tabular: false,
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ),
      ],
    );
  }
}
