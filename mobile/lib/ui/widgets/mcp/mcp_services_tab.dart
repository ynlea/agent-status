import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../empty_state.dart';
import 'mcp_common_widgets.dart';
import 'mcp_service_detail_sheet.dart';
import 'mcp_session_detail_sheet.dart';

enum _ServiceScopeFilter { all, shared, localOnly }
enum _ServiceStatusFilter { all, running, sleeping, disabled }

/// Tab 1（工具服务）：
/// - 仅展示当前选中设备的默认可见服务（全设备共享 + 本机专属），彻底剥离项目专属服务（归属「项目」页）
/// - 通过顶栏右侧统一设备切换器按设备分视角管理
/// - 宽屏（>=1040）呈现数据表；中窄屏与手机端自动切为独立卡片列表
class McpServicesTab extends ConsumerStatefulWidget {
  const McpServicesTab({
    super.key,
    required this.state,
    required this.machine,
    required this.onJumpToClients,
    this.onOpenImport,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;
  final VoidCallback onJumpToClients;
  final VoidCallback? onOpenImport;

  @override
  ConsumerState<McpServicesTab> createState() => _McpServicesTabState();
}

class _McpServicesTabState extends ConsumerState<McpServicesTab> {
  final _searchCtrl = TextEditingController();
  _ServiceScopeFilter _scopeFilter = _ServiceScopeFilter.all;
  _ServiceStatusFilter _statusFilter = _ServiceStatusFilter.all;
  String _lastHydrateMachineId = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureDeviceDetailLoaded();
    });
  }

  @override
  void didUpdateWidget(covariant McpServicesTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureDeviceDetailLoaded();
    });
  }

  void _ensureDeviceDetailLoaded() {
    final target = widget.machine;
    if (target == null) return;
    if (widget.state.machineDetails.containsKey(target.machineId)) return;
    if (_lastHydrateMachineId == target.machineId) return;
    _lastHydrateMachineId = target.machineId;
    unawaited(
      ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .loadMachineDetail(target.machineId, silent: true),
    );
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final screenW = MediaQuery.sizeOf(context).width;
    final desktopEdit = isMcpDesktopEditMode(context);
    final useTable = screenW >= 1040;
    final compactToolbar = screenW < 640;
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);

    final machines = collectKnownMcpMachines(widget.state);
    final selectedMachine = widget.machine;
    final effectiveFilterId = selectedMachine?.machineId;
    final isSingleDevice = selectedMachine != null;

    final unified = buildMcpAggregatedServices(
      widget.state,
      filterMachineId: effectiveFilterId,
    );

    final sharedCount = unified.where((e) => !e.isLocalOnly).length;
    final localCount = unified.where((e) => e.isLocalOnly).length;
    final hasBothScopes = sharedCount > 0 && localCount > 0;

    final runningCount = unified.where((e) => e.isRunning).length;
    final sleepingCount = unified.where((e) => e.isSleeping).length;
    final disabledCount = unified.where((e) => !e.effectiveEnabled).length;
    final totalTools = unified.fold<int>(0, (sum, e) => sum + e.exposedTools);
    final totalMemory = unified.fold<int>(0, (sum, e) => sum + e.memoryBytes);

    final query = _searchCtrl.text.trim().toLowerCase();
    final visibleServices = unified.where((e) {
      if (_scopeFilter == _ServiceScopeFilter.shared && e.isLocalOnly) {
        return false;
      }
      if (_scopeFilter == _ServiceScopeFilter.localOnly && !e.isLocalOnly) {
        return false;
      }
      if (_statusFilter == _ServiceStatusFilter.running && !e.isRunning) {
        return false;
      }
      if (_statusFilter == _ServiceStatusFilter.sleeping && !e.isSleeping) {
        return false;
      }
      if (_statusFilter == _ServiceStatusFilter.disabled &&
          e.effectiveEnabled) {
        return false;
      }
      if (query.isNotEmpty && !e.searchHaystack.contains(query)) {
        return false;
      }
      return true;
    }).toList();

    final hasActiveFilter = _scopeFilter != _ServiceScopeFilter.all ||
        _statusFilter != _ServiceStatusFilter.all ||
        query.isNotEmpty;
    final busy = widget.state.busyHint != null;

    // 计算当前视野内可一键休眠的在线设备列表（仅按默认作用域下存在运行中服务的设备判断）
    final sleepableMachineIds = <String>[];
    if (isSingleDevice) {
      if (selectedMachine.online && runningCount > 0) {
        sleepableMachineIds.add(selectedMachine.machineId);
      }
    } else {
      final runningMachines = <String>{};
      for (final item in unified) {
        for (final d in item.devices) {
          if (d.machine.online && d.isRunning) {
            runningMachines.add(d.machine.machineId);
          }
        }
      }
      sleepableMachineIds.addAll(runningMachines);
    }
    final canSleepAll = sleepableMachineIds.isNotEmpty;

    // 活跃对话与异常提示按当前设备范围收集
    final scopedMachines = isSingleDevice ? [selectedMachine] : machines;
    final activeSessions = <(MCPMachineOverviewItem, MCPActiveSession)>[];
    final errorEntries = <(MCPMachineOverviewItem, String)>[];
    MCPMachineOverviewItem? pendingSyncMachine;
    var pendingSyncTotal = 0;

    for (final m in scopedMachines) {
      final d = widget.state.detailFor(m.machineId);
      final sum = d?.summary ?? m.summary;
      if (sum.lastError.trim().isNotEmpty) {
        errorEntries.add((m, sum.lastError.trim()));
      }
      if (sum.pendingSyncSessions > 0) {
        pendingSyncMachine ??= m;
        pendingSyncTotal += sum.pendingSyncSessions;
      }
      for (final s in d?.activeSessions ?? const <MCPActiveSession>[]) {
        activeSessions.add((m, s));
      }
    }

    Future<void> toggleLocalOnMachine(
      String machineId,
      String upstreamId,
      bool enabled,
    ) async {
      final ov = resolveMachineOverride(widget.state, machineId) ??
          MCPDeviceOverride(machineId: machineId);
      final nextList = [
        for (final u in ov.localUpstreams)
          u.id == upstreamId ? u.copyWith(enabled: enabled) : u,
      ];
      await repo.upsertDeviceOverride(ov.copyWith(localUpstreams: nextList));
    }

    Future<void> toggleFieldOverrideOnMachine(
      String machineId,
      String serviceId,
      MCPUpstreamOverride existing,
      bool enabled,
    ) async {
      final ov = resolveMachineOverride(widget.state, machineId) ??
          MCPDeviceOverride(machineId: machineId);
      final nextMap = Map<String, MCPUpstreamOverride>.from(
        ov.upstreamOverrides,
      );
      nextMap[serviceId] = MCPUpstreamOverride(
        enabled: enabled,
        command: existing.command,
        args: existing.args,
        env: existing.env,
        cwd: existing.cwd,
        url: existing.url,
        headers: existing.headers,
      );
      await repo.upsertDeviceOverride(ov.copyWith(upstreamOverrides: nextMap));
    }

    void handleToggle(McpAggregatedServiceItem item, bool enabled) {
      if (item.isSingleDeviceView && selectedMachine != null) {
        if (item.singleDeviceLocalTemplate != null) {
          unawaited(
            toggleLocalOnMachine(
              selectedMachine.machineId,
              item.upstreamId,
              enabled,
            ),
          );
          return;
        }
        if (item.singleDeviceFieldOverride != null) {
          unawaited(
            toggleFieldOverrideOnMachine(
              selectedMachine.machineId,
              item.serviceId,
              item.singleDeviceFieldOverride!,
              enabled,
            ),
          );
          return;
        }
        if (item.globalTemplate != null) {
          unawaited(repo.toggleGlobalUpstream(item.globalTemplate!, enabled));
        }
        return;
      }

      if (item.globalTemplate != null) {
        unawaited(repo.toggleGlobalUpstream(item.globalTemplate!, enabled));
      } else if (item.devices.length == 1 &&
          item.devices.first.localTemplate != null) {
        unawaited(
          toggleLocalOnMachine(
            item.devices.first.machine.machineId,
            item.upstreamId,
            enabled,
          ),
        );
      }
    }

    VoidCallback? openDetailFor(McpAggregatedServiceItem item) {
      MCPMachineOverviewItem? target;
      if (selectedMachine != null) {
        target = selectedMachine;
      } else if (item.directTargetMachine != null) {
        target = item.directTargetMachine;
      } else if (item.devices.isNotEmpty) {
        target = item.devices
                .cast<McpServiceDeviceSlice?>()
                .firstWhere(
                  (d) => d!.machine.online && d.hasAnyOverride,
                  orElse: () => null,
                )
                ?.machine ??
            item.devices
                .cast<McpServiceDeviceSlice?>()
                .firstWhere(
                  (d) => d!.machine.online,
                  orElse: () => null,
                )
                ?.machine ??
            item.devices.first.machine;
      } else {
        target = widget.machine;
      }
      if (target == null) return null;
      final pickedMachine = target;
      final isLocalContext = item.isLocalOnly ||
          (item.isSingleDeviceView && item.singleDeviceLocalTemplate != null);
      final aggregatedView =
          !item.isSingleDeviceView && (machines.length > 1 || item.overrideCount > 0);

      return () => unawaited(
            showMcpServiceDetailSheet(
              context,
              machineId: pickedMachine.machineId,
              machineName: pickedMachine.machineName,
              serviceId: item.serviceId,
              upstreamId: item.upstreamId,
              isLocalOnly: isLocalContext,
              machineOnline: pickedMachine.online,
              aggregatedView: aggregatedView,
            ),
          );
    }

    final metaParts = <String>[
      if (unified.isNotEmpty) ...[
        '$runningCount 运行',
        '$sleepingCount 休眠',
        if (totalTools > 0) '$totalTools 工具',
        if (totalMemory > 0) formatMemoryBytes(totalMemory),
      ],
    ];

    final importMachine = selectedMachine ?? widget.machine;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const McpDesktopOnlyHintCard(
            compact: true,
            title: '手机端为快捷控台',
            subtitle: '可开关服务、休眠唤醒与查看状态；一键导入、新建服务与接入客户端请在桌面端操作。',
          ),
          const SizedBox(height: 12),
        ],
        if (errorEntries.isNotEmpty) ...[
          McpInlineErrorBanner(
            message: errorEntries.length == 1
                ? (isSingleDevice
                    ? errorEntries.first.$2
                    : '${errorEntries.first.$1.machineName}：${errorEntries.first.$2}')
                : '${errorEntries.first.$1.machineName} 等 ${errorEntries.length} 台设备存在异常：${errorEntries.first.$2}',
          ),
          const SizedBox(height: 14),
        ],
        if (pendingSyncMachine != null && pendingSyncTotal > 0) ...[
          McpPendingSyncBanner(
            pendingSessions: pendingSyncTotal,
            machineLabel: isSingleDevice
                ? pendingSyncMachine.machineName
                : '${pendingSyncMachine.machineName} 等设备',
            busy: busy,
            onFlush: () =>
                unawaited(repo.flushPrefixCache(pendingSyncMachine!.machineId)),
          ),
          const SizedBox(height: 14),
        ],

        // 搜索与状态筛选工具条
        if (unified.isNotEmpty || hasActiveFilter) ...[
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 38,
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (_) => setState(() {}),
                    style: TextStyle(fontSize: 13, color: c.textPrimary),
                    decoration: InputDecoration(
                      hintText: '搜索服务名、标识或命令',
                      hintStyle: TextStyle(fontSize: 13, color: c.textTertiary),
                      filled: true,
                      fillColor: c.card,
                      prefixIcon: Icon(
                        Icons.search_rounded,
                        size: 17,
                        color: c.textTertiary,
                      ),
                      suffixIcon: _searchCtrl.text.isEmpty
                          ? null
                          : IconButton(
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() {});
                              },
                              icon: Icon(
                                Icons.close_rounded,
                                size: 15,
                                color: c.textTertiary,
                              ),
                            ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(QingyaRadius.md),
                        borderSide: BorderSide(color: c.hairline),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(QingyaRadius.md),
                        borderSide: BorderSide(
                          color: c.primary.withValues(alpha: 0.72),
                          width: 1.2,
                        ),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                    ),
                  ),
                ),
              ),
              if (!compactToolbar && hasActiveFilter) ...[
                const SizedBox(width: 8),
                TextButton(
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() {
                      _scopeFilter = _ServiceScopeFilter.all;
                      _statusFilter = _ServiceStatusFilter.all;
                    });
                  },
                  child: const Text('重置'),
                ),
              ],
              if (canSleepAll) ...[
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '全部休眠',
                  icon: Icons.bedtime_outlined,
                  compact: !desktopEdit,
                  onTap: busy
                      ? null
                      : () {
                          for (final mid in sleepableMachineIds) {
                            unawaited(repo.sleepAllServices(mid));
                          }
                        },
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilterPill(
                label: '全部',
                count: unified.length,
                selected: _scopeFilter == _ServiceScopeFilter.all &&
                    _statusFilter == _ServiceStatusFilter.all,
                onTap: () => setState(() {
                  _scopeFilter = _ServiceScopeFilter.all;
                  _statusFilter = _ServiceStatusFilter.all;
                }),
              ),
              if (runningCount > 0)
                FilterPill(
                  label: '运行中',
                  count: runningCount,
                  dotColor: c.done,
                  selected: _statusFilter == _ServiceStatusFilter.running,
                  onTap: () => setState(
                    () => _statusFilter =
                        _statusFilter == _ServiceStatusFilter.running
                            ? _ServiceStatusFilter.all
                            : _ServiceStatusFilter.running,
                  ),
                ),
              if (sleepingCount > 0)
                FilterPill(
                  label: '已休眠',
                  count: sleepingCount,
                  dotColor: c.working,
                  selected: _statusFilter == _ServiceStatusFilter.sleeping,
                  onTap: () => setState(
                    () => _statusFilter =
                        _statusFilter == _ServiceStatusFilter.sleeping
                            ? _ServiceStatusFilter.all
                            : _ServiceStatusFilter.sleeping,
                  ),
                ),
              if (disabledCount > 0)
                FilterPill(
                  label: '已停用',
                  count: disabledCount,
                  dotColor: c.offline,
                  selected: _statusFilter == _ServiceStatusFilter.disabled,
                  onTap: () => setState(
                    () => _statusFilter =
                        _statusFilter == _ServiceStatusFilter.disabled
                            ? _ServiceStatusFilter.all
                            : _ServiceStatusFilter.disabled,
                  ),
                ),
              if (hasBothScopes) ...[
                FilterPill(
                  label: '全设备共享',
                  count: sharedCount,
                  selected: _scopeFilter == _ServiceScopeFilter.shared,
                  onTap: () => setState(
                    () => _scopeFilter =
                        _scopeFilter == _ServiceScopeFilter.shared
                            ? _ServiceScopeFilter.all
                            : _ServiceScopeFilter.shared,
                  ),
                ),
                FilterPill(
                  label: isSingleDevice ? '仅此设备' : '设备专属',
                  count: localCount,
                  dotColor: c.device,
                  selected: _scopeFilter == _ServiceScopeFilter.localOnly,
                  onTap: () => setState(
                    () => _scopeFilter =
                        _scopeFilter == _ServiceScopeFilter.localOnly
                            ? _ServiceScopeFilter.all
                            : _ServiceScopeFilter.localOnly,
                  ),
                ),
              ],
              if (compactToolbar && hasActiveFilter)
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() {
                      _scopeFilter = _ServiceScopeFilter.all;
                      _statusFilter = _ServiceStatusFilter.all;
                    });
                  },
                  child: const Text('重置', style: TextStyle(fontSize: 12)),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
            child: Row(
              children: [
                QingyaBreathingDot(
                  color: runningCount > 0 ? c.done : c.textTertiary,
                  size: 6.5,
                  breathing: runningCount > 0,
                ),
                const SizedBox(width: 7),
                Text(
                  'MCP服务（${visibleServices.length}）',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                if (metaParts.isNotEmpty) ...[
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      metaParts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],

        // 服务主列表：宽屏数据表 / 中窄屏独立卡片
        QingyaFadeThroughSwitcher(
          child: visibleServices.isEmpty
              ? KeyedSubtree(
                  key: ValueKey(
                    'mcp-svc-empty-${_scopeFilter.name}-${_statusFilter.name}-$hasActiveFilter',
                  ),
                  child: DashboardCard(
                    child: EmptyState(
                      compact: true,
                      icon: hasActiveFilter
                          ? Icons.search_off_rounded
                          : Icons.extension_outlined,
                      title: hasActiveFilter ? '没有匹配的服务' : '还没有配置工具服务',
                      subtitle: hasActiveFilter
                          ? '试试换个关键词，或清空筛选条件查看。'
                          : (desktopEdit && importMachine != null
                              ? '点右上角「一键导入」收拢本机已有配置，或点「添加服务」手动新增。'
                              : '在轻芽桌面端导入或添加服务后，将自动同步到这里。'),
                      action: (!hasActiveFilter &&
                              desktopEdit &&
                              importMachine != null &&
                              importMachine.online &&
                              widget.onOpenImport != null)
                          ? FilledButton.icon(
                              onPressed: widget.onOpenImport,
                              icon: const Icon(
                                Icons.auto_fix_high_rounded,
                                size: 16,
                              ),
                              label: const Text('一键导入'),
                            )
                          : null,
                    ),
                  ),
                )
              : useTable
                  ? KeyedSubtree(
                      key: ValueKey(
                        'mcp-svc-table-${_scopeFilter.name}-${_statusFilter.name}',
                      ),
                      child: McpDataTableCard(
                        header: const Row(
                          children: [
                            Expanded(
                              flex: 5,
                              child: McpTableHeadCell(label: '服务'),
                            ),
                            SizedBox(width: 12),
                            SizedBox(
                              width: 164,
                              child: McpTableHeadCell(label: '归属'),
                            ),
                            SizedBox(width: 12),
                            SizedBox(
                              width: 112,
                              child: McpTableHeadCell(label: '状态'),
                            ),
                            SizedBox(width: 12),
                            SizedBox(
                              width: 78,
                              child:
                                  McpTableHeadCell(label: '工具', alignEnd: true),
                            ),
                            SizedBox(width: 12),
                            SizedBox(
                              width: 76,
                              child:
                                  McpTableHeadCell(label: '内存', alignEnd: true),
                            ),
                            SizedBox(width: 132),
                          ],
                        ),
                        rows: [
                          for (var i = 0; i < visibleServices.length; i++)
                            QingyaEntrance(
                              key: ValueKey(
                                'mcp-svc-row-${visibleServices[i].serviceId}',
                              ),
                              index: i,
                              offsetY: 6,
                              child: _UnifiedServiceTableRow(
                                item: visibleServices[i],
                                busy: busy,
                                onOpenDetail: openDetailFor(visibleServices[i]),
                                onToggleEnabled: (v) =>
                                    handleToggle(visibleServices[i], v),
                                onWake: visibleServices[i]
                                            .directTargetMachine ==
                                        null
                                    ? null
                                    : () => unawaited(
                                          repo.wakeService(
                                            visibleServices[i]
                                                .directTargetMachine!
                                                .machineId,
                                            visibleServices[i].serviceId,
                                          ),
                                        ),
                                onSleep: visibleServices[i]
                                            .directTargetMachine ==
                                        null
                                    ? null
                                    : () => unawaited(
                                          repo.sleepService(
                                            visibleServices[i]
                                                .directTargetMachine!
                                                .machineId,
                                            visibleServices[i].serviceId,
                                          ),
                                        ),
                              ),
                            ),
                        ],
                      ),
                    )
                  : Column(
                      key: ValueKey(
                        'mcp-svc-cards-${_scopeFilter.name}-${_statusFilter.name}',
                      ),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < visibleServices.length; i++) ...[
                          if (i > 0) const SizedBox(height: 10),
                          QingyaEntrance(
                            key: ValueKey(
                              'mcp-svc-card-${visibleServices[i].serviceId}',
                            ),
                            index: i,
                            child: _UnifiedServiceCard(
                              item: visibleServices[i],
                              busy: busy,
                              onOpenDetail: openDetailFor(visibleServices[i]),
                              onToggleEnabled: (v) =>
                                  handleToggle(visibleServices[i], v),
                              onWake: visibleServices[i].directTargetMachine ==
                                      null
                                  ? null
                                  : () => unawaited(
                                        repo.wakeService(
                                          visibleServices[i]
                                              .directTargetMachine!
                                              .machineId,
                                          visibleServices[i].serviceId,
                                        ),
                                      ),
                              onSleep: visibleServices[i].directTargetMachine ==
                                      null
                                  ? null
                                  : () => unawaited(
                                        repo.sleepService(
                                          visibleServices[i]
                                              .directTargetMachine!
                                              .machineId,
                                          visibleServices[i].serviceId,
                                        ),
                                      ),
                            ),
                          ),
                        ],
                      ],
                    ),
        ),

        // 活跃对话轻量折叠区（复用全站 QingyaCollapsibleSection）
        if (activeSessions.isNotEmpty) ...[
          const SizedBox(height: 14),
          QingyaCollapsibleSection(
            title: '当前有 ${activeSessions.length} 个活跃对话正连接此网关',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < activeSessions.length; i++) ...[
                  if (i > 0)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 6),
                      child: QingyaDashedDivider(),
                    ),
                  InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    onTap: () => unawaited(
                      showMcpSessionDetailSheet(
                        context,
                        machineId: activeSessions[i].$1.machineId,
                        machineName: activeSessions[i].$1.machineName,
                        session: activeSessions[i].$2,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: 4,
                        horizontal: 2,
                      ),
                      child: Row(
                        children: [
                          McpStatusDot(
                            color: activeSessions[i].$2.pendingSync
                                ? c.working
                                : c.done,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      activeSessions[i]
                                              .$2
                                              .clientName
                                              .isNotEmpty
                                          ? activeSessions[i].$2.clientName
                                          : mcpClientDisplayName(
                                              activeSessions[i].$2.clientKind,
                                            ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    if (!isSingleDevice &&
                                        machines.length > 1)
                                      McpTagPill(
                                        label:
                                            activeSessions[i].$1.machineName,
                                        color: c.textSecondary,
                                        background: c.surfaceSubtle,
                                      ),
                                    if (activeSessions[i]
                                        .$2
                                        .agentSessionName
                                        .isNotEmpty)
                                      McpTagPill(
                                        label: activeSessions[i]
                                            .$2
                                            .agentSessionName,
                                        color: c.primary,
                                        background: c.primarySoft,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  [
                                    if (activeSessions[i]
                                        .$2
                                        .projectId
                                        .isNotEmpty)
                                      '项目 ${activeSessions[i].$2.projectId}',
                                    '${activeSessions[i].$2.toolCount} 个工具',
                                    if (activeSessions[i].$2.pendingSync)
                                      '待同步更新',
                                  ].join(' · '),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: activeSessions[i].$2.pendingSync
                                        ? c.working
                                        : c.textTertiary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (activeSessions[i].$2.pendingSync)
                            McpSoftActionButton(
                              label: '更新',
                              compact: true,
                              onTap: () => unawaited(
                                repo.flushPrefixCache(
                                  activeSessions[i].$1.machineId,
                                  sessionIds: [activeSessions[i].$2.sessionId],
                                ),
                              ),
                            )
                          else
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 16,
                              color: c.textTertiary,
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }
}

({Color fg, Color bg, String label}) _aggregatedStateStyle(
  QingyaPalette c,
  McpAggregatedServiceItem item,
) {
  final multiDevice = !item.isSingleDeviceView && item.devices.length > 1;
  if (!multiDevice) {
    final enabled = item.effectiveEnabled;
    final runtime = item.directRuntime;
    if (!enabled) {
      return (fg: c.textTertiary, bg: c.surfaceSubtle, label: '已停用');
    }
    if (runtime == null) {
      return (fg: c.done, bg: c.doneSoft, label: '就绪');
    }
    return switch (runtime.status) {
      kMCPLifecycleRunning => (fg: c.done, bg: c.doneSoft, label: '运行中'),
      kMCPLifecycleSleeping => (fg: c.working, bg: c.workingSoft, label: '已休眠'),
      kMCPLifecycleStarting => (fg: c.working, bg: c.workingSoft, label: '启动中'),
      kMCPLifecycleFailed => (fg: c.confirm, bg: c.confirmSoft, label: '故障'),
      _ => (
          fg: c.textSecondary,
          bg: c.surfaceSubtle,
          label: mcpLifecycleStateLabel(runtime.status),
        ),
    };
  }

  // 多设备聚合状态汇总
  final total = item.activeDeviceCount;
  if (!item.effectiveEnabled && item.runningDeviceCount == 0) {
    return (fg: c.textTertiary, bg: c.surfaceSubtle, label: '已停用');
  }
  if (item.runningDeviceCount > 0) {
    return (
      fg: c.done,
      bg: c.doneSoft,
      label: '${item.runningDeviceCount}/$total 运行',
    );
  }
  if (item.failedDeviceCount > 0) {
    return (
      fg: c.confirm,
      bg: c.confirmSoft,
      label: '${item.failedDeviceCount}/$total 故障',
    );
  }
  if (item.sleepingDeviceCount == total && total > 0) {
    return (fg: c.working, bg: c.workingSoft, label: '全部休眠');
  }
  if (item.sleepingDeviceCount > 0) {
    return (
      fg: c.working,
      bg: c.workingSoft,
      label: '${item.sleepingDeviceCount}/$total 休眠',
    );
  }
  return (fg: c.done, bg: c.doneSoft, label: '就绪');
}

/// 归属标签组合（主标签 + 可选覆盖提示小标）。
({
  String primaryLabel,
  bool accentPrimary,
  String? secondaryLabel,
}) _scopeBadgeInfo(McpAggregatedServiceItem item) {
  if (item.isSingleDeviceView) {
    if (item.overridesGlobalOnCurrentDevice) {
      return (
        primaryLabel: '覆盖全局',
        accentPrimary: true,
        secondaryLabel: null,
      );
    }
    if (item.isLocalOnly) {
      final name = item.singleDeviceMachine?.machineName.trim() ?? '';
      return (
        primaryLabel: name.isNotEmpty ? '仅 $name' : '仅此设备',
        accentPrimary: true,
        secondaryLabel: null,
      );
    }
    return (
      primaryLabel: '全设备共享',
      accentPrimary: false,
      secondaryLabel: null,
    );
  }

  // 全部设备视图
  if (item.hasGlobalTemplate) {
    return (
      primaryLabel: '全设备共享',
      accentPrimary: false,
      secondaryLabel:
          item.overrideCount > 0 ? '含 ${item.overrideCount} 台本机覆盖' : null,
    );
  }
  if (item.devices.length == 1) {
    final name = item.devices.first.machine.machineName.trim();
    return (
      primaryLabel: name.isNotEmpty ? '仅 $name' : '仅此设备',
      accentPrimary: true,
      secondaryLabel: null,
    );
  }
  if (item.devices.length > 1) {
    return (
      primaryLabel: '${item.devices.length} 台设备专属',
      accentPrimary: true,
      secondaryLabel: null,
    );
  }
  return (
    primaryLabel: '仅此设备',
    accentPrimary: true,
    secondaryLabel: null,
  );
}

String _serviceSubtitleText(McpAggregatedServiceItem item) {
  if (item.firstError.isNotEmpty) return item.firstError;
  final kindText =
      item.transport == kMCPTransportStdio ? '本机命令' : '远程服务';
  final parts = <String>[kindText];
  if (!item.isSingleDeviceView &&
      item.isLocalOnly &&
      item.devices.length > 1) {
    final names = item.devices
        .map((d) => d.machine.machineName.trim())
        .where((n) => n.isNotEmpty)
        .take(3)
        .join('、');
    if (names.isNotEmpty) parts.add(names);
  }
  if (!item.isSingleDeviceView &&
      item.hasGlobalTemplate &&
      item.runningDeviceCount > 0 &&
      item.failedDeviceCount > 0) {
    parts.add('${item.failedDeviceCount} 台异常');
  }
  return parts.join(' · ');
}

class _UnifiedServiceTableRow extends StatelessWidget {
  const _UnifiedServiceTableRow({
    required this.item,
    required this.busy,
    required this.onOpenDetail,
    required this.onToggleEnabled,
    required this.onWake,
    required this.onSleep,
  });

  final McpAggregatedServiceItem item;
  final bool busy;
  final VoidCallback? onOpenDetail;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback? onWake;
  final VoidCallback? onSleep;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final enabled = item.effectiveEnabled;
    final runtime = item.directRuntime;
    final targetMachine = item.directTargetMachine;
    final st = _aggregatedStateStyle(c, item);
    final badge = _scopeBadgeInfo(item);
    final subtitle = _serviceSubtitleText(item);
    final hasError = item.firstError.isNotEmpty;

    final canDirectLifecycle =
        targetMachine != null && targetMachine.online && enabled && runtime != null && runtime.supportsLifecycle;
    final canWake = canDirectLifecycle &&
        (runtime.status == kMCPLifecycleSleeping ||
            runtime.status == kMCPLifecycleStopped);
    final canSleep =
        canDirectLifecycle && runtime.status == kMCPLifecycleRunning;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.55),
        onTap: onOpenDetail,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Expanded(
                flex: 5,
                child: Row(
                  children: [
                    McpStatusDot(color: st.fg, size: 8),
                    const SizedBox(width: 12),
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        mcpServiceSemanticIcon(
                          item.upstreamId,
                          item.displayName,
                          item.transport,
                        ),
                        size: 17,
                        color: enabled ? c.textPrimary : c.textTertiary,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            item.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: enabled ? c.textPrimary : c.textTertiary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: hasError ? c.confirm : c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 164,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    McpTagPill(
                      label: badge.primaryLabel,
                      color: badge.accentPrimary ? c.device : c.textSecondary,
                      background:
                          badge.accentPrimary ? c.deviceSoft : c.surfaceSubtle,
                    ),
                    if (badge.secondaryLabel != null) ...[
                      const SizedBox(height: 4),
                      McpTagPill(
                        label: badge.secondaryLabel!,
                        color: c.device,
                        background: c.deviceSoft,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 112,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: st.bg,
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        McpStatusDot(color: st.fg, size: 5.5),
                        const SizedBox(width: 5),
                        Text(
                          st.label,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: st.fg,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 78,
                child: Text(
                  item.exposedTools > 0 ? '${item.exposedTools} 工具' : '—',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: item.exposedTools > 0
                        ? c.textPrimary
                        : c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 76,
                child: Text(
                  item.memoryBytes > 0
                      ? formatMemoryBytes(item.memoryBytes)
                      : '—',
                  textAlign: TextAlign.right,
                  style: qingyaMonoStyle(size: 12, color: c.textTertiary),
                ),
              ),
              SizedBox(
                width: 132,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (canWake && onWake != null)
                      IconButton(
                        tooltip: '唤醒服务',
                        visualDensity: VisualDensity.compact,
                        onPressed: busy ? null : onWake,
                        icon: Icon(
                          Icons.play_arrow_rounded,
                          size: 18,
                          color: c.primary,
                        ),
                      ),
                    if (canSleep && onSleep != null)
                      IconButton(
                        tooltip: '暂停休眠',
                        visualDensity: VisualDensity.compact,
                        onPressed: busy ? null : onSleep,
                        icon: Icon(
                          Icons.bedtime_outlined,
                          size: 17,
                          color: c.textSecondary,
                        ),
                      ),
                    if (item.canToggle)
                      Switch(
                        value: enabled,
                        onChanged: busy ? null : onToggleEnabled,
                      ),
                    const SizedBox(width: 2),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 17,
                      color: c.textTertiary,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UnifiedServiceCard extends StatelessWidget {
  const _UnifiedServiceCard({
    required this.item,
    required this.busy,
    required this.onOpenDetail,
    required this.onToggleEnabled,
    required this.onWake,
    required this.onSleep,
  });

  final McpAggregatedServiceItem item;
  final bool busy;
  final VoidCallback? onOpenDetail;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback? onWake;
  final VoidCallback? onSleep;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final enabled = item.effectiveEnabled;
    final runtime = item.directRuntime;
    final targetMachine = item.directTargetMachine;
    final st = _aggregatedStateStyle(c, item);
    final badge = _scopeBadgeInfo(item);
    final subtitle = _serviceSubtitleText(item);
    final hasError = item.firstError.isNotEmpty;

    final canDirectLifecycle =
        targetMachine != null && targetMachine.online && enabled && runtime != null && runtime.supportsLifecycle;
    final canWake = canDirectLifecycle &&
        (runtime.status == kMCPLifecycleSleeping ||
            runtime.status == kMCPLifecycleStopped);
    final canSleep =
        canDirectLifecycle && runtime.status == kMCPLifecycleRunning;

    final Color? topAccent = item.isFailed
        ? c.confirm
        : (enabled
            ? (runtime?.status == kMCPLifecycleRunning
                ? c.done.withValues(alpha: 0.78)
                : (runtime?.status == kMCPLifecycleSleeping
                    ? c.working.withValues(alpha: 0.65)
                    : c.done.withValues(alpha: 0.42)))
            : null);

    return QingyaTapScale(
      onTap: onOpenDetail,
      child: Container(
        decoration: BoxDecoration(
          color: item.isFailed
              ? Color.lerp(c.card, c.confirm, c.isDark ? 0.06 : 0.025)
              : c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(
            color: item.isFailed
                ? c.confirm.withValues(alpha: 0.35)
                : c.hairline,
          ),
          boxShadow: c.cardShadow,
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            hoverColor: c.surfaceSubtle.withValues(alpha: 0.45),
            onTap: onOpenDetail,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (topAccent != null)
                  SizedBox(
                    height: item.isFailed ? 2.2 : 1.8,
                    child: ColoredBox(color: topAccent),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: c.surfaceSubtle,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.sm),
                              border: Border.all(color: c.hairline, width: 0.7),
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              mcpServiceSemanticIcon(
                                item.upstreamId,
                                item.displayName,
                                item.transport,
                              ),
                              size: 18,
                              color: enabled ? c.textPrimary : c.textTertiary,
                            ),
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.displayName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: enabled
                                        ? c.textPrimary
                                        : c.textTertiary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: hasError
                                        ? c.confirm
                                        : c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (item.canToggle) ...[
                            const SizedBox(width: 6),
                            Switch(
                              value: enabled,
                              onChanged: busy ? null : onToggleEnabled,
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 10),
                      const QingyaDashedDivider(),
                      const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: st.bg,
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.pill),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  McpStatusDot(color: st.fg, size: 5.5),
                                  const SizedBox(width: 5),
                                  Text(
                                    st.label,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: st.fg,
                                      fontFeatures: kTabularFigures,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            McpTagPill(
                              label: badge.primaryLabel,
                              color: badge.accentPrimary
                                  ? c.device
                                  : c.textSecondary,
                              background: badge.accentPrimary
                                  ? c.deviceSoft
                                  : c.surfaceSubtle,
                            ),
                            if (badge.secondaryLabel != null)
                              McpTagPill(
                                label: badge.secondaryLabel!,
                                color: c.device,
                                background: c.deviceSoft,
                              ),
                            if (item.exposedTools > 0)
                              Text(
                                '${item.exposedTools} 工具',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textSecondary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            if (item.memoryBytes > 0)
                              Text(
                                formatMemoryBytes(item.memoryBytes),
                                style: qingyaMonoStyle(
                                  size: 11,
                                  color: c.textTertiary,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (canWake && onWake != null)
                        IconButton(
                          tooltip: '唤醒服务',
                          visualDensity: VisualDensity.compact,
                          onPressed: busy ? null : onWake,
                          icon: Icon(
                            Icons.play_arrow_rounded,
                            size: 18,
                            color: c.primary,
                          ),
                        ),
                      if (canSleep && onSleep != null)
                        IconButton(
                          tooltip: '暂停休眠',
                          visualDensity: VisualDensity.compact,
                          onPressed: busy ? null : onSleep,
                          icon: Icon(
                            Icons.bedtime_outlined,
                            size: 17,
                            color: c.textSecondary,
                          ),
                        ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: c.textTertiary,
                      ),
                    ],
                  ),
                ],
              ),
            ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
