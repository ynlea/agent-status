import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';
import 'mcp_tool_override_sheet.dart';

/// 单个服务的综合详情抽屉（宽屏右侧滑出 + 支持下钻工具面包屑，手机底部弹层）。
Future<void> showMcpServiceDetailSheet(
  BuildContext context, {
  required String machineId,
  required String machineName,
  required String serviceId,
  required String upstreamId,
  required bool isLocalOnly,
  required bool machineOnline,
  bool aggregatedView = false,
}) {
  return showMcpDetailPanel<void>(
    context,
    title: upstreamId,
    drawerWidth: 680,
    child: _McpServiceDetailBody(
      machineId: machineId,
      machineName: machineName,
      serviceId: serviceId,
      upstreamId: upstreamId,
      isLocalOnly: isLocalOnly,
      machineOnline: machineOnline,
      aggregatedView: aggregatedView,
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
    this.aggregatedView = false,
  });

  final String machineId;
  final String machineName;
  final String serviceId;
  final String upstreamId;
  final bool isLocalOnly;
  final bool machineOnline;
  final bool aggregatedView;

  @override
  ConsumerState<_McpServiceDetailBody> createState() =>
      _McpServiceDetailBodyState();
}

class _McpServiceDetailBodyState extends ConsumerState<_McpServiceDetailBody> {
  static const int _secTools = 0;
  static const int _secOverride = 1;
  static const int _secLogs = 2;
  static const int _secDevices = 3;

  late int _section;
  late String _activeMachineId;
  String _toolQuery = '';
  bool _testing = false;
  MCPUpstreamTestResult? _testResult;
  bool _logsLoading = false;
  MCPServiceLogsResult? _logs;
  String? _logsError;

  @override
  void initState() {
    super.initState();
    _activeMachineId = widget.machineId;
    _section = widget.aggregatedView ? _secDevices : _secTools;
  }

  void _selectMachine(String machineId, {int? jumpToSection}) {
    if (machineId == _activeMachineId && jumpToSection == null) return;
    setState(() {
      if (machineId != _activeMachineId) {
        _activeMachineId = machineId;
        _testResult = null;
        _logs = null;
        _logsError = null;
      }
      if (jumpToSection != null) {
        _section = jumpToSection;
      }
    });
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    if (ref.read(mcpGatewayRepositoryProvider).detailFor(machineId) == null) {
      unawaited(repo.loadMachineDetail(machineId, silent: true));
    }
    if (_section == _secLogs) {
      unawaited(_loadLogs());
    }
  }

  Future<void> _runTest() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final res = await ref
        .read(mcpGatewayRepositoryProvider.notifier)
        .testUpstream(_activeMachineId, widget.serviceId);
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
          .getServiceLogs(_activeMachineId, widget.serviceId);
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
          .clearServiceLogs(_activeMachineId, widget.serviceId);
      await _loadLogs();
    } catch (e) {
      if (mounted) setState(() => _logsError = '$e');
    }
  }

  String _scopeFromServiceId(String sid) {
    final idx = sid.indexOf('/');
    if (idx <= 0) return kMCPScopeGlobal;
    return sid.substring(0, idx).trim();
  }

  Future<void> _saveLocalUpstreamOnMachine(
    McpGatewayState mcpState,
    McpGatewayRepository repo,
    String machineId,
    MCPUpstreamTemplate edited,
  ) async {
    final base = resolveMachineOverride(mcpState, machineId) ??
        MCPDeviceOverride(machineId: machineId);
    final found = base.localUpstreams.any((u) => u.id == edited.id);
    final nextList = found
        ? [
            for (final item in base.localUpstreams)
              item.id == edited.id ? edited : item,
          ]
        : [...base.localUpstreams, edited];
    await repo.upsertDeviceOverride(base.copyWith(localUpstreams: nextList));
  }

  Future<void> _removeLocalUpstreamOnMachine(
    McpGatewayState mcpState,
    McpGatewayRepository repo,
    String machineId,
    String upstreamId,
  ) async {
    final base = resolveMachineOverride(mcpState, machineId) ??
        MCPDeviceOverride(machineId: machineId);
    final next = base.localUpstreams.where((u) => u.id != upstreamId).toList();
    await repo.upsertDeviceOverride(base.copyWith(localUpstreams: next));
  }

  Future<void> _removeFieldOverrideOnMachine(
    McpGatewayState mcpState,
    McpGatewayRepository repo,
    String machineId,
  ) async {
    final base = resolveMachineOverride(mcpState, machineId) ??
        MCPDeviceOverride(machineId: machineId);
    final nextMap = Map<String, MCPUpstreamOverride>.from(
      base.upstreamOverrides,
    )
      ..remove(widget.serviceId)
      ..remove(widget.upstreamId);
    await repo.upsertDeviceOverride(base.copyWith(upstreamOverrides: nextMap));
  }

  Future<void> _editFieldOverrideOnMachine(
    BuildContext context,
    McpGatewayState mcpState,
    McpGatewayRepository repo,
    MCPMachineOverviewItem machine,
  ) async {
    final base = resolveMachineOverride(mcpState, machine.machineId) ??
        MCPDeviceOverride(machineId: machine.machineId);
    final res = await showMcpUpstreamOverrideEditorSheet(
      context,
      machineName: machine.machineName,
      baseTemplates: mcpState.config?.upstreams ?? const [],
      existingOverrides: base.upstreamOverrides,
      initialServiceId: widget.serviceId,
    );
    if (res == null) return;
    final nextMap = Map<String, MCPUpstreamOverride>.from(
      base.upstreamOverrides,
    );
    if (res.override == null) {
      nextMap.remove(res.serviceId);
    } else {
      nextMap[res.serviceId] = res.override!;
    }
    await repo.upsertDeviceOverride(base.copyWith(upstreamOverrides: nextMap));
  }

  void _closeDrawer(BuildContext context) {
    final drawer = QingyaDrawerStack.maybeOf(context);
    if (drawer != null) {
      drawer.pop();
    } else {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);

    ref.watch(
      statusRepositoryProvider.select((s) => s.machinesWorkspaceSignature),
    );
    final knownMachines = collectKnownMcpMachines(
      mcpState,
      allowedMachineIds:
          ref.read(statusRepositoryProvider).authoritativeMachineIds,
    );
    final activeMachine = knownMachines
            .cast<MCPMachineOverviewItem?>()
            .firstWhere(
              (m) => m?.machineId == _activeMachineId,
              orElse: () => null,
            ) ??
        MCPMachineOverviewItem(
          machineId: widget.machineId,
          machineName: widget.machineName,
          online: widget.machineOnline,
        );
    final activeDetail = mcpState.detailFor(activeMachine.machineId);
    final activeOverride =
        resolveMachineOverride(mcpState, activeMachine.machineId);

    final serviceScope = _scopeFromServiceId(widget.serviceId);
    final isProjectService = !isMcpDefaultScope(serviceScope);

    MCPUpstreamTemplate? globalTpl;
    MCPUpstreamTemplate? localTpl;
    MCPUpstreamTemplate? projectTpl;
    String? projectScopeId;

    if (isProjectService) {
      for (final p in mcpState.config?.projects ?? const <MCPProject>[]) {
        if (p.id != serviceScope) continue;
        for (final u in p.upstreams) {
          if (mcpServiceId(p.id, u.id) == widget.serviceId ||
              u.id == widget.upstreamId) {
            projectTpl = u;
            projectScopeId = p.id;
            break;
          }
        }
        if (projectTpl != null) break;
      }
    } else {
      for (final u
          in mcpState.config?.upstreams ?? const <MCPUpstreamTemplate>[]) {
        if (!isMcpDefaultScope(u.scope)) continue;
        if (u.serviceId == widget.serviceId || u.id == widget.upstreamId) {
          globalTpl = u;
          break;
        }
      }
      for (final u
          in activeOverride?.localUpstreams ?? const <MCPUpstreamTemplate>[]) {
        if (!isMcpDefaultScope(u.scope)) continue;
        if (u.serviceId == widget.serviceId || u.id == widget.upstreamId) {
          localTpl = u;
          break;
        }
      }
    }

    // 仅匹配对应作用域的运行态，避免项目级与全局/本机同名服务串台
    MCPUpstreamRuntime? runtime;
    if (isProjectService) {
      for (final r in activeDetail?.upstreams ?? const <MCPUpstreamRuntime>[]) {
        if (r.serviceId == widget.serviceId) {
          runtime = r;
          break;
        }
      }
    } else {
      runtime = findDefaultScopeRuntime(
        activeDetail,
        widget.serviceId,
        widget.upstreamId,
      );
    }

    final existingOverride = isProjectService
        ? null
        : (activeOverride?.upstreamOverrides[widget.serviceId] ??
            activeOverride?.upstreamOverrides[widget.upstreamId]);

    // 收集该服务在各设备上的生效切片（仅默认作用域服务）
    final deviceSlices = <McpServiceDeviceSlice>[];
    if (!isProjectService) {
      for (final m in knownMachines) {
        final ov = resolveMachineOverride(mcpState, m.machineId);
        MCPUpstreamTemplate? mLocal;
        for (final u in ov?.localUpstreams ?? const <MCPUpstreamTemplate>[]) {
          if (!isMcpDefaultScope(u.scope)) continue;
          if (u.serviceId == widget.serviceId || u.id == widget.upstreamId) {
            mLocal = u;
            break;
          }
        }
        final mFieldOv = ov?.upstreamOverrides[widget.serviceId] ??
            ov?.upstreamOverrides[widget.upstreamId];
        final mRuntime = findDefaultScopeRuntime(
          mcpState.detailFor(m.machineId),
          widget.serviceId,
          widget.upstreamId,
        );
        if (globalTpl != null || mLocal != null || mRuntime != null) {
          final effEnabled = mLocal?.enabled ??
              mFieldOv?.enabled ??
              globalTpl?.enabled ??
              mRuntime?.enabled ??
              true;
          deviceSlices.add(
            McpServiceDeviceSlice(
              machine: m,
              localTemplate: mLocal,
              fieldOverride: mFieldOv,
              runtime: mRuntime,
              effectiveEnabled: effEnabled,
            ),
          );
        }
      }
      if (deviceSlices.isEmpty) {
        deviceSlices.add(
          McpServiceDeviceSlice(
            machine: activeMachine,
            localTemplate: localTpl,
            fieldOverride: existingOverride,
            runtime: runtime,
            effectiveEnabled: localTpl?.enabled ??
                existingOverride?.enabled ??
                globalTpl?.enabled ??
                runtime?.enabled ??
                true,
          ),
        );
      }
    }

    final effectiveTpl = projectTpl ?? localTpl ?? globalTpl;
    final hasGlobalAndLocalOverlap = globalTpl != null && localTpl != null;
    final isPureLocal =
        !isProjectService && globalTpl == null && (localTpl != null || widget.isLocalOnly);

    final title = (effectiveTpl?.title.trim().isNotEmpty == true)
        ? effectiveTpl!.title.trim()
        : (runtime?.displayTitle ?? widget.upstreamId);
    final tools = runtime?.tools ?? const <MCPCatalogToolItem>[];
    final filteredTools = _toolQuery.trim().isEmpty
        ? tools
        : tools
            .where(
              (t) =>
                  t.originalName
                      .toLowerCase()
                      .contains(_toolQuery.trim().toLowerCase()) ||
                  t.effectiveName
                      .toLowerCase()
                      .contains(_toolQuery.trim().toLowerCase()) ||
                  t.effectiveDescription
                      .toLowerCase()
                      .contains(_toolQuery.trim().toLowerCase()) ||
                  t.description
                      .toLowerCase()
                      .contains(_toolQuery.trim().toLowerCase()),
            )
            .toList();

    final effectiveEnabled = projectTpl?.enabled ??
        localTpl?.enabled ??
        existingOverride?.enabled ??
        globalTpl?.enabled ??
        runtime?.enabled ??
        true;
    final stateLabel = runtime != null
        ? mcpLifecycleStateLabel(runtime.status)
        : (effectiveEnabled ? '已启用' : '已停用');
    final dotColor = runtime == null
        ? (effectiveEnabled ? c.done : c.offline)
        : switch (runtime.status) {
            kMCPLifecycleRunning => c.done,
            kMCPLifecycleSleeping || kMCPLifecycleStarting => c.working,
            kMCPLifecycleFailed => c.confirm,
            _ => c.offline,
          };

    final canWake = activeMachine.online &&
        runtime != null &&
        runtime.supportsLifecycle &&
        (runtime.status == kMCPLifecycleSleeping ||
            runtime.status == kMCPLifecycleStopped);
    final canSleep = activeMachine.online &&
        runtime != null &&
        runtime.supportsLifecycle &&
        runtime.status == kMCPLifecycleRunning;

    final isLocalMode = ref.watch(
      activeConnectionProvider.select((c) => c.isLocalMode),
    );
    final showDevicesSection = !isLocalMode &&
        !isProjectService &&
        (deviceSlices.length > 1 ||
            deviceSlices.any((s) => s.hasAnyOverride && globalTpl != null));
    final showOverrideSection =
        !isProjectService && globalTpl != null && localTpl == null;

    final sectionOptions = <(int, String)>[
      if (showDevicesSection) (_secDevices, '各设备 (${deviceSlices.length})'),
      (_secTools, '工具 (${tools.length})'),
      if (showOverrideSection) (_secOverride, '本机覆写'),
      (_secLogs, '日志'),
    ];
    final activeSection = sectionOptions.any((o) => o.$1 == _section)
        ? _section
        : sectionOptions.first.$1;

    final scopeSummary = projectScopeId != null
        ? '项目 $projectScopeId 专属'
        : hasGlobalAndLocalOverlap
            ? '${activeMachine.machineName} 本机覆盖全局'
            : (isPureLocal
                ? '仅 ${activeMachine.machineName} 本机'
                : (existingOverride != null
                    ? '全设备共享 · ${activeMachine.machineName} 已覆写'
                    : '全设备共享'));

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
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      ),
                      child: Icon(
                        mcpServiceSemanticIcon(
                          widget.upstreamId,
                          title,
                          effectiveTpl?.transport ?? runtime?.transport ?? '',
                        ),
                        size: 17,
                        color: c.textPrimary,
                      ),
                    ),
                    Positioned(
                      right: -2,
                      bottom: -2,
                      child: Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                          border: Border.all(color: c.card, width: 1.6),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(width: 11),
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
                          scopeSummary,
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
                  onPressed: () => _closeDrawer(context),
                  icon: const Icon(Icons.close_rounded, size: 19),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // 简洁操作栏（对齐轻芽柔和按钮）
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (activeMachine.online)
                  McpSoftActionButton(
                    label: '测试连接',
                    icon: Icons.bolt_rounded,
                    loading: _testing,
                    compact: true,
                    onTap: _testing ? null : () => unawaited(_runTest()),
                  ),
                if (canWake)
                  McpSoftActionButton(
                    label: '唤醒',
                    icon: Icons.play_arrow_rounded,
                    compact: true,
                    onTap: () => unawaited(
                      repo.wakeService(activeMachine.machineId, widget.serviceId),
                    ),
                  ),
                if (canSleep)
                  McpSoftActionButton(
                    label: '休眠',
                    icon: Icons.bedtime_outlined,
                    compact: true,
                    onTap: () => unawaited(
                      repo.sleepService(activeMachine.machineId, widget.serviceId),
                    ),
                  ),
                if (desktopEdit && effectiveTpl != null)
                  McpSoftActionButton(
                    label: hasGlobalAndLocalOverlap
                        ? '编辑本机版'
                        : (globalTpl != null && localTpl == null
                            ? '编辑全局配置'
                            : '编辑配置'),
                    icon: Icons.edit_outlined,
                    compact: true,
                    onTap: () async {
                      final edited = await showMcpUpstreamEditorSheet(
                        context,
                        initial: effectiveTpl,
                        scope: localTpl != null
                            ? ''
                            : (projectScopeId ?? kMCPScopeGlobal),
                        sheetTitle: '编辑服务 · $title',
                      );
                      if (edited == null) return;
                      if (localTpl != null) {
                        await _saveLocalUpstreamOnMachine(
                          mcpState,
                          repo,
                          activeMachine.machineId,
                          edited,
                        );
                      } else if (projectScopeId != null) {
                        await repo.upsertProjectUpstream(
                          projectScopeId,
                          edited,
                        );
                      } else {
                        await repo.upsertGlobalUpstream(edited);
                      }
                    },
                  ),
                if (desktopEdit && hasGlobalAndLocalOverlap)
                  McpSoftActionButton(
                    label: '移除本机版恢复全局',
                    icon: Icons.restore_rounded,
                    compact: true,
                    onTap: () async {
                      final ok = await showMcpConfirmDialog(
                        context,
                        title: '移除本机版并恢复全局',
                        message:
                            '确定移除 ${activeMachine.machineName} 上的本机版「$title」吗？移除后该设备将自动恢复使用全局配置。',
                        confirmLabel: '确认恢复',
                      );
                      if (!ok) return;
                      await _removeLocalUpstreamOnMachine(
                        mcpState,
                        repo,
                        activeMachine.machineId,
                        localTpl!.id,
                      );
                    },
                  ),
                if (desktopEdit &&
                    effectiveTpl != null &&
                    !hasGlobalAndLocalOverlap)
                  McpSoftActionButton(
                    label: '删除',
                    icon: Icons.delete_outline_rounded,
                    danger: true,
                    compact: true,
                    onTap: () async {
                      final confirmed = await showMcpConfirmDialog(
                        context,
                        title: '删除工具服务',
                        message: localTpl != null
                            ? '确定从 ${activeMachine.machineName} 删除本机专属服务「$title」吗？'
                            : '确定删除服务「$title」吗？删除后将从在线设备的网关中移除该服务。',
                      );
                      if (!confirmed) return;
                      if (localTpl != null) {
                        await _removeLocalUpstreamOnMachine(
                          mcpState,
                          repo,
                          activeMachine.machineId,
                          localTpl.id,
                        );
                      } else if (projectScopeId != null) {
                        await repo.deleteProjectUpstream(
                          projectScopeId,
                          effectiveTpl.id,
                        );
                      } else {
                        await repo.deleteGlobalUpstream(effectiveTpl.id);
                      }
                      if (context.mounted) {
                        _closeDrawer(context);
                      }
                    },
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
                if (idx == _secLogs && _logs == null && !_logsLoading) {
                  unawaited(_loadLogs());
                }
              },
            ),
            if (!isLocalMode &&
                activeSection != _secDevices &&
                deviceSlices.length > 1) ...[
              const SizedBox(height: 10),
              _buildInlineDeviceBar(c, deviceSlices, activeMachine),
            ],
            const SizedBox(height: 12),

            // 内部区域内容
            Expanded(
              child: switch (activeSection) {
                _secDevices => _buildDevicesSection(
                    context,
                    c,
                    desktopEdit,
                    mcpState,
                    repo,
                    globalTpl,
                    deviceSlices,
                    activeMachine,
                    title,
                  ),
                _secOverride => _buildOverrideSection(
                    context,
                    c,
                    desktopEdit,
                    mcpState,
                    repo,
                    activeMachine,
                    existingOverride,
                  ),
                _secLogs => _buildLogsSection(c, activeMachine),
                _ => _buildToolsSection(
                    context,
                    c,
                    mcpState,
                    activeMachine,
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

  Widget _buildInlineDeviceBar(
    QingyaPalette c,
    List<McpServiceDeviceSlice> slices,
    MCPMachineOverviewItem activeMachine,
  ) {
    return Row(
      children: [
        Text(
          '当前查看设备',
          style: TextStyle(fontSize: 12, color: c.textTertiary),
        ),
        const SizedBox(width: 8),
        PopupMenuButton<String>(
          tooltip: '切换查看设备',
          initialValue: activeMachine.machineId,
          onSelected: (mid) => _selectMachine(mid),
          itemBuilder: (ctx) => [
            for (final s in slices)
              PopupMenuItem<String>(
                value: s.machine.machineId,
                child: Row(
                  children: [
                    McpStatusDot(
                      color: !s.machine.online
                          ? c.offline
                          : (s.isRunning
                              ? c.done
                              : (s.isFailed ? c.confirm : c.working)),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.machine.machineName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight:
                              s.machine.machineId == activeMachine.machineId
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                        ),
                      ),
                    ),
                    if (s.machine.machineId == activeMachine.machineId)
                      Icon(Icons.check_rounded, size: 15, color: c.primary),
                  ],
                ),
              ),
          ],
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: 0.78),
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              border: Border.all(color: c.hairline, width: 0.8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                McpStatusDot(
                  color: activeMachine.online ? c.done : c.offline,
                  size: 6,
                ),
                const SizedBox(width: 6),
                Text(
                  activeMachine.machineName,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 15,
                  color: c.textTertiary,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDevicesSection(
    BuildContext context,
    QingyaPalette c,
    bool desktopEdit,
    McpGatewayState mcpState,
    McpGatewayRepository repo,
    MCPUpstreamTemplate? globalTpl,
    List<McpServiceDeviceSlice> slices,
    MCPMachineOverviewItem activeMachine,
    String serviceTitle,
  ) {
    return ListView.separated(
      itemCount: slices.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (ctx, i) {
        final slice = slices[i];
        final m = slice.machine;
        final rt = slice.runtime;
        final isSelected = m.machineId == activeMachine.machineId;
        final isLocalOverride = globalTpl != null && slice.hasLocalVersion;
        final isFieldOverride =
            globalTpl != null && !slice.hasLocalVersion && slice.hasFieldOverride;

        final String versionLabel;
        final Color versionColor;
        final Color versionBg;
        if (isLocalOverride) {
          versionLabel = '本机版 · 覆盖全局';
          versionColor = c.device;
          versionBg = c.deviceSoft;
        } else if (isFieldOverride) {
          versionLabel = '本机覆写';
          versionColor = c.primary;
          versionBg = c.primarySoft;
        } else if (globalTpl != null) {
          versionLabel = '全局版';
          versionColor = c.textSecondary;
          versionBg = c.surfaceSubtle;
        } else {
          versionLabel = '本机专属';
          versionColor = c.device;
          versionBg = c.deviceSoft;
        }

        final String runLabel;
        final Color runColor;
        if (!m.online) {
          runLabel = '离线';
          runColor = c.textTertiary;
        } else if (!slice.effectiveEnabled) {
          runLabel = '已停用';
          runColor = c.textTertiary;
        } else if (rt == null) {
          runLabel = '就绪';
          runColor = c.done;
        } else {
          runLabel = mcpLifecycleStateLabel(rt.status);
          runColor = switch (rt.status) {
            kMCPLifecycleRunning => c.done,
            kMCPLifecycleSleeping || kMCPLifecycleStarting => c.working,
            kMCPLifecycleFailed => c.confirm,
            _ => c.textSecondary,
          };
        }

        final canWake = m.online &&
            slice.effectiveEnabled &&
            rt != null &&
            rt.supportsLifecycle &&
            (rt.status == kMCPLifecycleSleeping ||
                rt.status == kMCPLifecycleStopped);
        final canSleep = m.online &&
            slice.effectiveEnabled &&
            rt != null &&
            rt.supportsLifecycle &&
            rt.status == kMCPLifecycleRunning;

        final endpointHint = () {
          final tpl = slice.localTemplate ?? globalTpl;
          final ov = slice.fieldOverride;
          final cmd = (ov?.command ?? '').trim().isNotEmpty
              ? '${ov!.command!.trim()} ${(ov.args ?? const []).join(' ')}'.trim()
              : (tpl?.command.trim().isNotEmpty == true
                  ? '${tpl!.command.trim()} ${tpl.args.join(' ')}'.trim()
                  : '');
          final url = (ov?.url ?? '').trim().isNotEmpty
              ? ov!.url!.trim()
              : (tpl?.url.trim() ?? '');
          return cmd.isNotEmpty ? cmd : url;
        }();

        return Container(
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.52 : 0.65),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: isSelected
                  ? c.primary.withValues(alpha: 0.38)
                  : c.hairline,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  McpStatusDot(color: runColor, size: 7.5),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      m.machineName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  McpTagPill(
                    label: versionLabel,
                    color: versionColor,
                    background: versionBg,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    runLabel,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: runColor,
                    ),
                  ),
                ],
              ),
              if (endpointHint.isNotEmpty ||
                  (rt != null &&
                      (rt.exposedTools > 0 || rt.memoryBytes > 0))) ...[
                const SizedBox(height: 6),
                Text(
                  [
                    if (rt != null && rt.exposedTools > 0)
                      '${rt.exposedTools} 工具',
                    if (rt != null && rt.memoryBytes > 0)
                      formatMemoryBytes(rt.memoryBytes),
                    if (endpointHint.isNotEmpty) endpointHint,
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: qingyaMonoStyle(
                    size: 11.5,
                    color: c.textTertiary,
                    tabular: false,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (canWake)
                    McpSoftActionButton(
                      label: '唤醒',
                      icon: Icons.play_arrow_rounded,
                      compact: true,
                      onTap: () => unawaited(
                        repo.wakeService(m.machineId, widget.serviceId),
                      ),
                    ),
                  if (canSleep)
                    McpSoftActionButton(
                      label: '休眠',
                      icon: Icons.bedtime_outlined,
                      compact: true,
                      onTap: () => unawaited(
                        repo.sleepService(m.machineId, widget.serviceId),
                      ),
                    ),
                  if (desktopEdit && slice.hasLocalVersion)
                    McpSoftActionButton(
                      label: '编辑本机版',
                      icon: Icons.edit_outlined,
                      compact: true,
                      onTap: () async {
                        final edited = await showMcpUpstreamEditorSheet(
                          context,
                          initial: slice.localTemplate,
                          scope: '',
                          machineName: m.machineName,
                          sheetTitle: '编辑本机版 · ${m.machineName}',
                        );
                        if (edited == null) return;
                        await _saveLocalUpstreamOnMachine(
                          mcpState,
                          repo,
                          m.machineId,
                          edited,
                        );
                      },
                    ),
                  if (desktopEdit && isLocalOverride)
                    McpSoftActionButton(
                      label: '删掉本机版恢复全局',
                      icon: Icons.restore_rounded,
                      danger: true,
                      compact: true,
                      onTap: () async {
                        final ok = await showMcpConfirmDialog(
                          context,
                          title: '恢复全局版本',
                          message:
                              '确定移除 ${m.machineName} 上的本机版「$serviceTitle」吗？移除后将自动恢复使用全局配置。',
                          confirmLabel: '确认恢复',
                        );
                        if (!ok) return;
                        await _removeLocalUpstreamOnMachine(
                          mcpState,
                          repo,
                          m.machineId,
                          slice.localTemplate!.id,
                        );
                      },
                    ),
                  if (desktopEdit && globalTpl != null && !slice.hasLocalVersion)
                    McpSoftActionButton(
                      label: isFieldOverride ? '编辑覆写' : '设本机覆写',
                      icon: Icons.tune_rounded,
                      compact: true,
                      onTap: () => unawaited(
                        _editFieldOverrideOnMachine(context, mcpState, repo, m),
                      ),
                    ),
                  if (desktopEdit && isFieldOverride)
                    McpSoftActionButton(
                      label: '恢复全局',
                      icon: Icons.restore_rounded,
                      compact: true,
                      onTap: () => unawaited(
                        _removeFieldOverrideOnMachine(
                          mcpState,
                          repo,
                          m.machineId,
                        ),
                      ),
                    ),
                  if (desktopEdit && globalTpl == null && slice.hasLocalVersion)
                    McpSoftActionButton(
                      label: '删除',
                      icon: Icons.delete_outline_rounded,
                      danger: true,
                      compact: true,
                      onTap: () async {
                        final ok = await showMcpConfirmDialog(
                          context,
                          title: '删除本机服务',
                          message:
                              '确定从 ${m.machineName} 移除本机专属服务「$serviceTitle」吗？',
                        );
                        if (!ok) return;
                        await _removeLocalUpstreamOnMachine(
                          mcpState,
                          repo,
                          m.machineId,
                          slice.localTemplate!.id,
                        );
                        if (slices.length <= 1 && context.mounted) {
                          _closeDrawer(context);
                        }
                      },
                    ),
                  McpSoftActionButton(
                    label: '查看工具',
                    icon: Icons.build_outlined,
                    compact: true,
                    onTap: () => _selectMachine(
                      m.machineId,
                      jumpToSection: _secTools,
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildToolsSection(
    BuildContext context,
    QingyaPalette c,
    McpGatewayState mcpState,
    MCPMachineOverviewItem activeMachine,
    List<MCPCatalogToolItem> filteredTools,
    int totalTools,
  ) {
    if (totalTools == 0) {
      return Center(
        child: Text(
          activeMachine.online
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
                    machineId: activeMachine.machineId,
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
    McpGatewayRepository repo,
    MCPMachineOverviewItem activeMachine,
    MCPUpstreamOverride? existingOverride,
  ) {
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
          '默认继承全局配置；如果 ${activeMachine.machineName} 的安装路径、启动命令或环境变量不同，可在这里单独覆写。',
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
                McpSoftActionButton(
                  label: '设置本机覆写',
                  compact: true,
                  onTap: () => unawaited(
                    _editFieldOverrideOnMachine(
                      context,
                      mcpState,
                      repo,
                      activeMachine,
                    ),
                  ),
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
                    McpSoftActionButton(
                      label: '编辑覆写',
                      compact: true,
                      onTap: () => unawaited(
                        _editFieldOverrideOnMachine(
                          context,
                          mcpState,
                          repo,
                          activeMachine,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () => unawaited(
                        _removeFieldOverrideOnMachine(
                          mcpState,
                          repo,
                          activeMachine.machineId,
                        ),
                      ),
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

  Widget _buildLogsSection(
    QingyaPalette c,
    MCPMachineOverviewItem activeMachine,
  ) {
    if (!activeMachine.online) {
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
              onPressed: _logsLoading
                  ? null
                  : () async {
                      final ok = await showMcpConfirmDialog(
                        context,
                        title: '清空运行日志',
                        message: '确定清空当前服务的本机运行日志吗？',
                        confirmLabel: '确认清空',
                      );
                      if (ok) unawaited(_clearLogs());
                    },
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
