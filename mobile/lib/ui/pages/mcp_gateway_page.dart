import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/prefs/active_connection.dart';
import '../../data/repo/mcp_repository.dart';
import '../../data/repo/skill_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/mcp_models.dart';
import '../../domain/mcp_service_catalog.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/mcp/mcp_calls_tab.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/mcp/mcp_editors.dart';
import '../widgets/mcp/mcp_import_wizard.dart';
import '../widgets/mcp/mcp_live_routing_panel.dart';
import '../widgets/mcp/mcp_services_tab.dart';
import '../widgets/mcp/mcp_settings_sheet.dart';
import '../widgets/workspace/workspace_fleet_bar.dart';
import '../widgets/workspace/workspace_navigation.dart';

/// 轻芽多设备 MCP 网关主页面（与总览 / 会话 / 设备 / 调用记录完全同源视觉与版心规范）：
/// - 全 5 大子页统一按设备分视角展示，设备切换器固定置于顶栏右侧
/// - 桌面端由侧边栏「MCP 网关」分组直达 5 大子页，调用日志顶栏 1:1 对齐分析「调用记录」页
/// - 手机端保持单行等高顶栏（右侧含紧凑设备切换与设置），页签分段条自然下沉至内容区顶部
class McpGatewayPage extends ConsumerStatefulWidget {
  const McpGatewayPage({
    super.key,
    this.initialMachineId,
    this.initialTab,
    this.managedByShell = false,
  });

  final String? initialMachineId;
  final int? initialTab;
  final bool managedByShell;

  @override
  ConsumerState<McpGatewayPage> createState() => _McpGatewayPageState();
}

class _McpGatewayPageState extends ConsumerState<McpGatewayPage> {
  final _scrollCtrl = QingyaScrollController();
  String _hydratedMachineId = '';
  String _syncedCallsMachineId = '';
  int _lastTab = kMcpTabRouting;
  bool _reverseTab = false;

  List<MCPMachineOverviewItem> _orderedMachines(
    McpGatewayState state, {
    Set<String>? allowedMachineIds,
  }) {
    final all = collectKnownMcpMachines(
      state,
      allowedMachineIds: allowedMachineIds,
    );
    return [
      for (final m in all)
        if (m.online) m,
      for (final m in all)
        if (!m.online) m,
    ];
  }

  MCPMachineOverviewItem? _resolveSelectedMachine(
    List<MCPMachineOverviewItem> machines,
    String? selectedId, {
    required ActiveConnection connection,
  }) {
    if (machines.isEmpty) return null;
    if (connection.isLocalMode) {
      final localId = connection.localMachineId.trim();
      if (localId.isNotEmpty) {
        for (final m in machines) {
          if (m.machineId == localId) return m;
        }
      }
      return machines.where((m) => m.online).firstOrNull ?? machines.first;
    }
    final trimmed = (selectedId ?? '').trim();
    if (trimmed.isNotEmpty) {
      for (final m in machines) {
        if (m.machineId == trimmed) return m;
      }
    }
    return machines.where((m) => m.online).firstOrNull ?? machines.first;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final initMid = widget.initialMachineId?.trim();
      if (initMid != null && initMid.isNotEmpty) {
        syncWorkspaceMachineSelection(ref, initMid);
      }
      if (widget.initialTab != null) {
        if (widget.initialTab == kMcpTabClients) {
          navigateToAgents(context, ref, machineId: initMid);
          return;
        }
        if (widget.initialTab == kMcpTabProjects) {
          navigateToProjects(context, ref, machineId: initMid);
          return;
        }
        ref.read(mcpGatewayTabProvider.notifier).state =
            widget.initialTab!.clamp(kMcpTabRouting, kMcpTabCalls);
      }
      final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
      unawaited(() async {
        await repo.ensureInitialized();
        if (!mounted) return;
        final curState = ref.read(mcpGatewayRepositoryProvider);
        final machines = _orderedMachines(curState);
        final selected = _resolveSelectedMachine(
          machines,
          ref.read(mcpSelectedMachineIdProvider),
          connection: ref.read(activeConnectionProvider),
        );
        if (selected != null) {
          if (ref.read(activeConnectionProvider).isLocalMode ||
              (ref.read(mcpSelectedMachineIdProvider) ?? '').trim().isEmpty) {
            ref.read(mcpSelectedMachineIdProvider.notifier).state =
                selected.machineId;
          }
          if (!curState.machineDetails.containsKey(selected.machineId)) {
            await repo.loadMachineDetail(selected.machineId, silent: true);
          }
          if (!mounted) return;
          if (ref.read(mcpGatewayTabProvider) == kMcpTabCalls &&
              ref.read(mcpGatewayRepositoryProvider).callsFilter.machineId !=
                  selected.machineId) {
            await repo.loadCalls(
              filter: ref
                  .read(mcpGatewayRepositoryProvider)
                  .callsFilter
                  .copyWith(machineId: selected.machineId),
              refreshAnalytics: true,
            );
          }
        }
      }());
    });
  }

  @override
  void didUpdateWidget(covariant McpGatewayPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextMid = widget.initialMachineId?.trim();
    if (nextMid != null &&
        nextMid.isNotEmpty &&
        nextMid != oldWidget.initialMachineId?.trim()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _selectMachine(nextMid);
      });
    }
    if (widget.initialTab != null &&
        widget.initialTab != oldWidget.initialTab) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _switchTab(widget.initialTab!);
      });
    }
  }

  void _selectMachine(String machineId) {
    final trimmed = machineId.trim();
    if (trimmed.isEmpty) return;
    final prev = (ref.read(mcpSelectedMachineIdProvider) ?? '').trim();
    if (prev == trimmed) return;
    syncWorkspaceMachineSelection(ref, trimmed);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final cur = ref.read(mcpGatewayRepositoryProvider);
    if (!cur.machineDetails.containsKey(trimmed)) {
      unawaited(repo.loadMachineDetail(trimmed, silent: true));
    }
    if (ref.read(mcpGatewayTabProvider) == kMcpTabCalls) {
      _syncedCallsMachineId = trimmed;
      unawaited(
        repo.loadCalls(
          filter: cur.callsFilter.copyWith(machineId: trimmed),
          refreshAnalytics: true,
        ),
      );
    }
  }

  void _switchTab(int tab) {
    if (tab == kMcpTabClients) {
      navigateToAgents(
        context,
        ref,
        machineId: ref.read(mcpSelectedMachineIdProvider),
      );
      return;
    }
    if (tab == kMcpTabProjects) {
      navigateToProjects(
        context,
        ref,
        machineId: ref.read(mcpSelectedMachineIdProvider),
      );
      return;
    }
    final next = tab.clamp(kMcpTabRouting, kMcpTabCalls);
    if (next != _lastTab) {
      _reverseTab = next < _lastTab;
      _lastTab = next;
    }
    ref.read(mcpGatewayTabProvider.notifier).state = next;
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.jumpTo(0);
    }
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final cur = ref.read(mcpGatewayRepositoryProvider);
    final selected = _resolveSelectedMachine(
      _orderedMachines(cur),
      ref.read(mcpSelectedMachineIdProvider),
      connection: ref.read(activeConnectionProvider),
    );
    if (next != kMcpTabCalls && selected != null) {
      if (!cur.machineDetails.containsKey(selected.machineId)) {
        unawaited(repo.loadMachineDetail(selected.machineId, silent: true));
      }
    }
    if (next == kMcpTabCalls) {
      final targetMid = selected?.machineId ?? '';
      if (cur.callsPage == null || cur.callsFilter.machineId != targetMid) {
        _syncedCallsMachineId = targetMid;
        unawaited(
          repo.loadCalls(
            filter: cur.callsFilter.copyWith(machineId: targetMid),
            refreshAnalytics: true,
          ),
        );
      } else if (cur.analytics == null) {
        unawaited(repo.loadAnalytics(silent: true));
      }
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshCurrentDevice(MCPMachineOverviewItem? machine) async {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    await repo.refreshAll();
    if (machine != null) {
      await repo.loadMachineDetail(machine.machineId, silent: true);
    }
  }

  Future<void> _openImportWizard(MCPMachineOverviewItem machine) async {
    final res = await showMcpImportWizardDialog(
      context,
      machineId: machine.machineId,
      machineName: machine.machineName,
    );
    if (!mounted || res == null) return;
    final parts = <String>[
      if (res.created > 0) '新增 ${res.created} 项',
      if (res.updated > 0) '更新 ${res.updated} 项',
      if (res.secretsCreated > 0) '保护 ${res.secretsCreated} 项密钥',
    ];
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          parts.isEmpty ? '已导入所选服务' : '导入完成：${parts.join('，')}',
        ),
      ),
    );
  }

  Future<void> _openCreateService(
    McpGatewayState mcpState,
    MCPMachineOverviewItem? selectedMachine, {
    required bool isLocalMode,
  }) async {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final tpl = await showMcpUpstreamEditorSheet(
      context,
      sheetTitle: '添加工具服务',
      machineName: selectedMachine?.machineName,
      allowScopeToggle: !isLocalMode && selectedMachine != null,
    );
    if (tpl == null) return;
    if (tpl.scope.isEmpty && selectedMachine != null) {
      final base = resolveMachineOverride(mcpState, selectedMachine.machineId) ??
          MCPDeviceOverride(machineId: selectedMachine.machineId);
      final nextList = [
        for (final u in base.localUpstreams)
          if (u.id != tpl.id) u,
        tpl,
      ];
      await repo.upsertDeviceOverride(
        MCPDeviceOverride(
          machineId: base.machineId,
          enabled: base.enabled,
          listenHost: base.listenHost,
          listenPort: base.listenPort,
          serverKey: base.serverKey,
          projectRoots: base.projectRoots,
          upstreamOverrides: base.upstreamOverrides,
          localUpstreams: nextList,
        ),
      );
    } else {
      await repo.upsertGlobalUpstream(tpl);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.managedByShell) {
      return ShellFreezeConsumer(builder: _buildContent);
    }
    return _buildContent(context, ref);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final viewport = viewportOf(context);
    final wide = viewport.isWide;
    final expanded = viewport.isExpanded;
    final hPad = qingyaHorizontalPadding(context);
    final conn = ref.watch(activeConnectionProvider);
    final isLocalMode = conn.isLocalMode;
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final connected =
        ref.watch(statusRepositoryProvider.select((s) => s.connected));
    ref.watch(
      statusRepositoryProvider.select((s) => s.machinesWorkspaceSignature),
    );
    final allowedMachineIds =
        ref.read(statusRepositoryProvider).authoritativeMachineIds;
    final rawTab =
        ref.watch(mcpGatewayTabProvider).clamp(kMcpTabRouting, kMcpTabCalls);
    final tabIndex =
        (rawTab == kMcpTabClients || rawTab == kMcpTabProjects)
            ? kMcpTabRouting
            : rawTab;

    ref.listen<int>(mcpGatewayTabProvider, (prev, next) {
      if (prev != null && prev != next) {
        _reverseTab = next < prev;
        _lastTab = next;
      }
      if (prev != next && _scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(0);
      }
      final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
      final cur = ref.read(mcpGatewayRepositoryProvider);
      final selected = _resolveSelectedMachine(
        _orderedMachines(
          cur,
          allowedMachineIds:
              ref.read(statusRepositoryProvider).authoritativeMachineIds,
        ),
        ref.read(mcpSelectedMachineIdProvider),
        connection: ref.read(activeConnectionProvider),
      );
      if (next != kMcpTabCalls && selected != null) {
        if (!cur.machineDetails.containsKey(selected.machineId)) {
          unawaited(repo.loadMachineDetail(selected.machineId, silent: true));
        }
      }
      if (next == kMcpTabCalls) {
        final targetMid = selected?.machineId ?? '';
        if (cur.callsPage == null || cur.callsFilter.machineId != targetMid) {
          _syncedCallsMachineId = targetMid;
          unawaited(
            repo.loadCalls(
              filter: cur.callsFilter.copyWith(machineId: targetMid),
              refreshAnalytics: true,
            ),
          );
        } else if (cur.analytics == null) {
          unawaited(repo.loadAnalytics(silent: true));
        }
      }
    });

    final machines = _orderedMachines(
      mcpState,
      allowedMachineIds: allowedMachineIds,
    );
    final currentSelectedId = ref.watch(mcpSelectedMachineIdProvider);
    final selectedMachine = _resolveSelectedMachine(
      machines,
      currentSelectedId,
      connection: conn,
    );

    // 本地单机模式自动锁定选中本机，保持子页与设置抽屉一致。
    if (isLocalMode &&
        selectedMachine != null &&
        (currentSelectedId ?? '').trim() != selectedMachine.machineId) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(mcpSelectedMachineIdProvider.notifier).state =
            selectedMachine.machineId;
      });
    }

    // 首次聚焦某设备时自动静默补齐该设备运行态详情。
    if (selectedMachine != null &&
        !mcpState.machineDetails.containsKey(selectedMachine.machineId) &&
        _hydratedMachineId != selectedMachine.machineId) {
      _hydratedMachineId = selectedMachine.machineId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(
          ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .loadMachineDetail(selectedMachine.machineId, silent: true),
        );
      });
    }

    // 调用日志页确保筛选始终与当前选中设备保持同步。
    if (tabIndex == kMcpTabCalls &&
        selectedMachine != null &&
        mcpState.callsFilter.machineId != selectedMachine.machineId &&
        _syncedCallsMachineId != selectedMachine.machineId) {
      _syncedCallsMachineId = selectedMachine.machineId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final cur = ref.read(mcpGatewayRepositoryProvider);
        unawaited(
          ref.read(mcpGatewayRepositoryProvider.notifier).loadCalls(
                filter: cur.callsFilter.copyWith(
                  machineId: selectedMachine.machineId,
                ),
                refreshAnalytics: true,
              ),
        );
      });
    }

    // 仅统计当前设备默认作用域服务（全局 + 本机专属），绝不混入项目专属服务。
    final serviceTotal = buildMcpAggregatedServices(
      mcpState,
      filterMachineId: selectedMachine?.machineId,
    ).length;

    final tabOptions = <(int, String)>[
      const (kMcpTabRouting, '实时路由'),
      (kMcpTabServices, serviceTotal > 0 ? 'MCP管理 ($serviceTotal)' : 'MCP管理'),
      const (kMcpTabCalls, '调用日志'),
    ];

    final showInlineSegmentBar = !wide || !widget.managedByShell;
    final segmentBar = showInlineSegmentBar
        ? SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SegmentedToggle<int>(
              compact: !wide,
              value: tabIndex,
              options: tabOptions,
              onChanged: _switchTab,
            ),
          )
        : null;

    final isRoutingTab = tabIndex == kMcpTabRouting;
    final isCallsTab = tabIndex == kMcpTabCalls;

    Widget buildTabBody({double? availableHeight}) => switch (tabIndex) {
          kMcpTabServices => McpServicesTab(
              state: mcpState,
              machine: selectedMachine,
              onOpenImport: selectedMachine == null || !selectedMachine.online
                  ? null
                  : () => unawaited(_openImportWizard(selectedMachine)),
              onJumpToClients: () => navigateToAgents(
                context,
                ref,
                machineId: selectedMachine?.machineId,
              ),
            ),
          kMcpTabCalls => McpCallsTab(
              state: mcpState,
              machine: selectedMachine,
            ),
          _ => McpLiveRoutingTab(
              state: mcpState,
              machine: selectedMachine,
              liveActive: (widget.managedByShell
                      ? ref.watch(mcpGatewayShellVisibleProvider)
                      : true) &&
                  tabIndex == kMcpTabRouting,
              availableHeight: availableHeight,
              onOpenImport: (m) => unawaited(_openImportWizard(m)),
              onJumpToServices: () => _switchTab(kMcpTabServices),
              onJumpToClients: () => navigateToAgents(
                context,
                ref,
                machineId: selectedMachine?.machineId,
              ),
              onJumpToCalls: () => _switchTab(kMcpTabCalls),
            ),
        };

    final busy = mcpState.busyHint != null;
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final callsFilter = mcpState.callsFilter;
    final callsTotal =
        mcpState.callsPage?.total ?? (mcpState.callsPage?.items.length ?? 0);

    final callsRangeToggle = buildMcpCallsRangeToggle(
      callsFilter,
      (r) => unawaited(
        repo.loadCalls(
          filter: callsFilter.copyWith(range: r, clearCustomDate: true),
        ),
      ),
    );

    final skillState = ref.watch(skillRepositoryProvider);
    final scopeId = ref.watch(workspaceScopeMachineIdProvider);
    final isServicesTab = tabIndex == kMcpTabServices;
    final wsMachines = (wide && isServicesTab && !isLocalMode)
        ? collectWorkspaceMachines(
            statusMachines: ref.read(statusRepositoryProvider).machines,
            mcpState: mcpState,
            skillState: skillState,
            restrictToStatusMachines: !conn.demoMode &&
                ref.read(statusRepositoryProvider).authoritativeMachineIds != null,
            filterByStatusMachines: !conn.demoMode,
          )
        : const <WorkspaceMachineItem>[];
    final isSingleFocus = !isLocalMode &&
        scopeId.isNotEmpty &&
        scopeId != kWorkspaceScopeAll;
    final servicesFleetBar =
        (wide && isServicesTab && !isLocalMode && wsMachines.isNotEmpty)
            ? WorkspaceFleetScopeBar(
                machines: wsMachines,
                selectedScopeId: isSingleFocus ? scopeId : kWorkspaceScopeAll,
                mcpState: mcpState,
                skillState: skillState,
                onSelectScope: (next) =>
                    syncWorkspaceMachineSelection(ref, next),
              )
            : null;

    final deviceMenu =
        (!(wide && isServicesTab) && !isLocalMode && selectedMachine != null)
            ? McpHeaderDeviceMenu(
                machines: machines,
                selectedMachine: selectedMachine,
                compact: !wide,
                onSelect: _selectMachine,
              )
            : null;

    Widget buildBusyBanner() => Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          margin: const EdgeInsets.only(bottom: 12),
          decoration: BoxDecoration(
            color: c.primarySoft,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: c.primary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  mcpState.busyHint!,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: c.primary,
                  ),
                ),
              ),
            ],
          ),
        );

    Widget buildListContent({double? availableHeight}) {
      // 固定各槽位数量，避免 busyHint 显隐导致 ListView.builder 索引偏移并卸载当前子页
      final sections = <Widget>[
        QingyaDisconnectBanner(
          connected: connected,
          error: mcpState.error,
          connection: conn,
          onRetry: () => unawaited(_refreshCurrentDevice(selectedMachine)),
        ),
        // 手机端：页签分段条自然下沉至内容区顶部
        if (!wide && segmentBar != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: segmentBar,
          )
        else
          const SizedBox.shrink(),
        if (mcpState.busyHint != null)
          buildBusyBanner()
        else
          const SizedBox.shrink(),
        if (mcpState.loading && !mcpState.initialized)
          const QingyaListSkeleton(itemCount: 4, showMetricsStrip: true)
        else
          QingyaSharedAxisSwitcher(
            reverse: _reverseTab,
            child: KeyedSubtree(
              key: ValueKey('mcp_tab_$tabIndex'),
              child: buildTabBody(availableHeight: availableHeight),
            ),
          ),
      ];

      return ListView.builder(
        controller: _scrollCtrl,
        physics: qingyaScrollPhysics(alwaysScrollable: true),
        cacheExtent: kQingyaScrollCacheExtent,
        padding: EdgeInsets.fromLTRB(
          wide ? hPad : 16,
          wide ? (isRoutingTab ? 10 : 16) : 12,
          wide ? hPad : 16,
          wide
              ? (isRoutingTab ? 16 : 40)
              : MediaQuery.paddingOf(context).bottom + 32,
        ),
        itemCount: sections.length,
        itemBuilder: (context, index) => sections[index],
      );
    }

    Widget buildLockedRoutingContent(double availableHeight) {
      return Padding(
        padding: EdgeInsets.fromLTRB(hPad, 10, hPad, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            QingyaDisconnectBanner(
              connected: connected,
              error: mcpState.error,
              connection: conn,
              onRetry: () => unawaited(_refreshCurrentDevice(selectedMachine)),
            ),
            if (mcpState.busyHint != null) buildBusyBanner(),
            Expanded(
              child: QingyaSharedAxisSwitcher(
                reverse: _reverseTab,
                child: KeyedSubtree(
                  key: ValueKey('mcp_tab_$tabIndex'),
                  child: buildTabBody(availableHeight: availableHeight),
                ),
              ),
            ),
          ],
        ),
      );
    }

    final scrollBody = wide
        ? (isRoutingTab
            // 实时路由舞台在桌面视口一屏锁定，中枢固定居中、左右通道独立轻滚；窗口极矮时回退整页滚动
            ? LayoutBuilder(
                builder: (context, constraints) {
                  final canLockStage = !(mcpState.loading && !mcpState.initialized) &&
                      constraints.hasBoundedHeight &&
                      constraints.maxHeight >= 460;
                  if (canLockStage) {
                    return buildLockedRoutingContent(constraints.maxHeight);
                  }
                  return buildListContent(
                    availableHeight: constraints.hasBoundedHeight
                        ? constraints.maxHeight
                        : null,
                  );
                },
              )
            : Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: kQingyaFluidMaxWidth,
                  ),
                  child: buildListContent(),
                ),
              ))
        : QingyaRefreshIndicator(
            onRefresh: isCallsTab
                ? () => repo.loadCalls(refreshAnalytics: true)
                : () => _refreshCurrentDevice(selectedMachine),
            child: buildListContent(),
          );

    final headerTitle = (wide && widget.managedByShell)
        ? switch (tabIndex) {
            kMcpTabServices => 'MCP 服务',
            kMcpTabCalls => '调用日志',
            _ => '实时路由',
          }
        : 'MCP 网关';
    final desktopEdit = isMcpDesktopEditMode(context);
    final showServiceActions = tabIndex == kMcpTabServices && desktopEdit;

    // 顶栏底部副栏：调用日志中等宽屏放时间范围条（对齐调用记录页），独立路由页放页签分段条
    Widget? headerBottom;
    if (wide && !widget.managedByShell) {
      headerBottom = servicesFleetBar != null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (segmentBar != null) ...[
                  segmentBar,
                  const SizedBox(height: 8),
                ],
                servicesFleetBar,
              ],
            )
          : segmentBar;
    } else if (servicesFleetBar != null) {
      headerBottom = servicesFleetBar;
    } else if (wide && !expanded && isCallsTab) {
      headerBottom = SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: callsRangeToggle,
      );
    }

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: headerTitle,
            loading: wide &&
                (mcpState.loading ||
                    busy ||
                    (isCallsTab && mcpState.callsLoading)),
            leading: (!wide && !widget.managedByShell)
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () {
                      if (context.canPop()) {
                        context.pop();
                      } else {
                        context.go('/devices');
                      }
                    },
                  )
                : null,
            // 调用日志页顶栏紧跟总数微标与实时绿点
            titleTrailing: (wide && isCallsTab && mcpState.callsPage != null)
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                        ),
                        child: Text(
                          formatCompactInt(callsTotal),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            fontFeatures: kTabularFigures,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                      if (connected && !callsFilter.hasCustomDate) ...[
                        const SizedBox(width: 6),
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: c.done,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ],
                  )
                : null,
            actions: [
              if (wide && showServiceActions)
                QingyaHeaderActionPill(
                  label: '添加服务',
                  icon: Icons.add_rounded,
                  primary: true,
                  onTap: busy
                      ? null
                      : () => unawaited(
                            _openCreateService(
                              mcpState,
                              selectedMachine,
                              isLocalMode: isLocalMode,
                            ),
                          ),
                ),
              if (wide &&
                  showServiceActions &&
                  selectedMachine != null &&
                  selectedMachine.online)
                QingyaHeaderActionPill(
                  label: '一键导入',
                  icon: Icons.auto_fix_high_rounded,
                  onTap: busy
                      ? null
                      : () => unawaited(_openImportWizard(selectedMachine)),
                ),
              if (isCallsTab && expanded) callsRangeToggle,
              if (deviceMenu != null) deviceMenu,
              if (isCallsTab) ...[
                if (wide)
                  QingyaHeaderIconButton(
                    icon: Icons.filter_list_rounded,
                    tooltip: '筛选',
                    badgeDot: callsFilter.extraFilterCount > 0,
                    badgeColor: c.primary,
                    onTap: () => unawaited(
                      showMcpCallsFilterSheet(
                        context,
                        state: mcpState,
                        filter: callsFilter,
                        onApply: (next) =>
                            unawaited(repo.loadCalls(filter: next)),
                      ),
                    ),
                  ),
                if (wide && callsTotal > 0)
                  QingyaHeaderIconButton(
                    icon: Icons.delete_sweep_outlined,
                    tooltip: '清空日志',
                    onTap: (busy || mcpState.callsLoading)
                        ? null
                        : () => unawaited(
                              confirmClearMcpCalls(
                                context,
                                ref,
                                mcpState,
                                machine: selectedMachine,
                              ),
                            ),
                  ),
                if (wide)
                  QingyaHeaderIconButton(
                    icon: Icons.refresh_rounded,
                    tooltip: '刷新日志',
                    loading: mcpState.callsLoading,
                    onTap: () => unawaited(
                      repo.loadCalls(refreshAnalytics: true),
                    ),
                  ),
              ] else if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: '刷新状态',
                  loading: mcpState.loading || busy,
                  onTap: () =>
                      unawaited(_refreshCurrentDevice(selectedMachine)),
                ),
              QingyaHeaderIconButton(
                icon: Icons.tune_rounded,
                tooltip: '网关设置',
                onTap: () => navigateToMcpGatewaySettings(context),
              ),
            ],
            bottom: headerBottom,
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}
