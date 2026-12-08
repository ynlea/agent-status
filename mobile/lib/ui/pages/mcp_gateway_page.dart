import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/mcp_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/mcp_models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/mcp/mcp_calls_tab.dart';
import '../widgets/mcp/mcp_clients_tab.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/mcp/mcp_editors.dart';
import '../widgets/mcp/mcp_import_wizard.dart';
import '../widgets/mcp/mcp_projects_tab.dart';
import '../widgets/mcp/mcp_services_tab.dart';
import '../widgets/mcp/mcp_settings_sheet.dart';

/// 轻芽多设备 MCP 网关主页面（与设备/调用记录/总览完全同源视觉体系）：
/// - 1360 统一版心 + QingyaGlassHeader 顶栏加载线 + QingyaHeaderActionPill 主操作 + 骨架屏
/// - 顶栏统一选定设备与「设置」抽屉，主导航为「服务 / 客户端 / 项目 / 调用」4 项
class McpGatewayPage extends ConsumerStatefulWidget {
  const McpGatewayPage({
    super.key,
    this.initialMachineId,
    this.managedByShell = false,
  });

  final String? initialMachineId;
  final bool managedByShell;

  @override
  ConsumerState<McpGatewayPage> createState() => _McpGatewayPageState();
}

class _McpGatewayPageState extends ConsumerState<McpGatewayPage> {
  final _scrollCtrl = QingyaScrollController();
  String? _loadedDetailId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final initMid = widget.initialMachineId?.trim();
      if (initMid != null && initMid.isNotEmpty) {
        ref.read(mcpSelectedMachineIdProvider.notifier).state = initMid;
      }
      unawaited(
        ref.read(mcpGatewayRepositoryProvider.notifier).ensureInitialized(),
      );
      if (initMid != null && initMid.isNotEmpty) {
        _loadedDetailId = initMid;
        unawaited(
          ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .loadMachineDetail(initMid, silent: true),
        );
      }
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
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh(String? activeId) async {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    await repo.refreshAll();
    if (activeId != null && activeId.isNotEmpty) {
      await repo.loadMachineDetail(activeId, silent: true);
    }
  }

  void _selectMachine(String machineId) {
    ref.read(mcpSelectedMachineIdProvider.notifier).state = machineId;
    _loadedDetailId = machineId;
    unawaited(
      ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .loadMachineDetail(machineId, silent: true),
    );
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
    MCPMachineOverviewItem? machine,
    MCPMachineDetailResponse? detail,
  ) async {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final tpl = await showMcpUpstreamEditorSheet(
      context,
      sheetTitle: '添加工具服务',
    );
    if (tpl == null) return;
    if (tpl.scope.isEmpty && machine != null && detail != null) {
      final list = [...detail.override.localUpstreams, tpl];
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
      await repo.upsertGlobalUpstream(tpl);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final connected =
        ref.watch(statusRepositoryProvider.select((s) => s.connected));
    final tabIndex = ref.watch(mcpGatewayTabProvider).clamp(0, 3);
    final selectedMachineId = ref.watch(mcpSelectedMachineIdProvider);
    final machines = mcpState.machines;

    final MCPMachineOverviewItem? activeMachine = machines.isEmpty
        ? null
        : machines.firstWhere(
            (m) => m.machineId == selectedMachineId,
            orElse: () => machines.first,
          );
    final activeDetail = activeMachine == null
        ? null
        : mcpState.detailFor(activeMachine.machineId);

    if (activeMachine != null &&
        _loadedDetailId != activeMachine.machineId &&
        activeDetail == null) {
      _loadedDetailId = activeMachine.machineId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(
          ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .loadMachineDetail(activeMachine.machineId, silent: true),
        );
      });
    }

    final serviceIds = <String>{
      for (final u in mcpState.config?.upstreams ?? const <MCPUpstreamTemplate>[])
        u.serviceId,
      for (final u
          in activeDetail?.override.localUpstreams ??
              const <MCPUpstreamTemplate>[])
        u.serviceId,
      for (final r in activeDetail?.upstreams ?? const <MCPUpstreamRuntime>[])
        r.serviceId,
    };
    final serviceTotal = serviceIds.length;
    final projectsCount = mcpState.config?.projects.length ?? 0;

    final tabOptions = <(int, String)>[
      (0, serviceTotal > 0 ? '服务 ($serviceTotal)' : '服务'),
      const (1, '客户端'),
      (2, projectsCount > 0 ? '项目 ($projectsCount)' : '项目'),
      const (3, '调用'),
    ];

    final segmentBar = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SegmentedToggle<int>(
        compact: !wide,
        value: tabIndex,
        options: tabOptions,
        onChanged: (idx) {
          ref.read(mcpGatewayTabProvider.notifier).state = idx;
          if (_scrollCtrl.hasClients) {
            _scrollCtrl.jumpTo(0);
          }
          if (idx == 3 && mcpState.callsPage == null) {
            unawaited(
              ref.read(mcpGatewayRepositoryProvider.notifier).loadCalls(),
            );
          }
        },
      ),
    );

    final Widget tabBody = switch (tabIndex) {
      1 => McpClientsTab(state: mcpState, machine: activeMachine),
      2 => McpProjectsTab(state: mcpState, machine: activeMachine),
      3 => McpCallsTab(state: mcpState, machine: activeMachine),
      _ => McpServicesTab(
          state: mcpState,
          machine: activeMachine,
          onOpenImport: activeMachine == null
              ? null
              : () => unawaited(_openImportWizard(activeMachine)),
          onJumpToClients: () {
            ref.read(mcpGatewayTabProvider.notifier).state = 1;
            if (_scrollCtrl.hasClients) _scrollCtrl.jumpTo(0);
          },
        ),
    };

    final listContent = ListView(
      controller: _scrollCtrl,
      physics: qingyaScrollPhysics(alwaysScrollable: true),
      cacheExtent: kQingyaScrollCacheExtent,
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 16,
        16,
        wide ? 24 : 16,
        wide ? 36 : MediaQuery.paddingOf(context).bottom + 32,
      ),
      children: [
        QingyaDisconnectBanner(
          connected: connected,
          error: mcpState.error,
          onRetry: () => unawaited(_refresh(activeMachine?.machineId)),
        ),
        if (mcpState.busyHint != null) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.8,
                    color: c.textTertiary,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    mcpState.busyHint!,
                    style: TextStyle(fontSize: 12, color: c.textSecondary),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (mcpState.loading && !mcpState.initialized)
          const QingyaListSkeleton(itemCount: 4, showMetricsStrip: true)
        else
          QingyaFadeSwitcher(
            child: KeyedSubtree(
              key: ValueKey('mcp_tab_$tabIndex'),
              child: tabBody,
            ),
          ),
      ],
    );

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1360),
              child: listContent,
            ),
          )
        : QingyaRefreshIndicator(
            onRefresh: () => _refresh(activeMachine?.machineId),
            child: listContent,
          );

    final deviceSwitcher = McpHeaderDeviceMenu(
      machines: machines,
      selectedMachineId: activeMachine?.machineId,
      onSelect: _selectMachine,
      compact: !wide,
    );

    final busy = mcpState.busyHint != null;

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '网关',
            loading: mcpState.loading || busy,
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
            titleTrailing: machines.isNotEmpty ? deviceSwitcher : null,
            actions: [
              if (wide && activeMachine != null)
                QingyaHeaderActionPill(
                  label: '一键导入',
                  icon: Icons.auto_fix_high_rounded,
                  primary: true,
                  onTap: (!activeMachine.online || busy)
                      ? null
                      : () => unawaited(_openImportWizard(activeMachine)),
                ),
              if (wide)
                QingyaHeaderActionPill(
                  label: '添加服务',
                  icon: Icons.add_rounded,
                  onTap: busy
                      ? null
                      : () => unawaited(
                            _openCreateService(activeMachine, activeDetail),
                          ),
                ),
              if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.sync_rounded,
                  tooltip: activeMachine?.online == true ? '立即同步配置' : '刷新',
                  loading: mcpState.loading || busy,
                  onTap: () {
                    if (activeMachine != null && activeMachine.online) {
                      unawaited(
                        ref
                            .read(mcpGatewayRepositoryProvider.notifier)
                            .syncMachineConfig(activeMachine.machineId),
                      );
                    } else {
                      unawaited(_refresh(activeMachine?.machineId));
                    }
                  },
                ),
              QingyaHeaderIconButton(
                icon: Icons.tune_rounded,
                tooltip: '网关设置（端口、密钥与令牌）',
                onTap: () => unawaited(
                  showMcpSettingsDrawer(
                    context,
                    selectedMachineId: activeMachine?.machineId,
                    onSelectMachine: _selectMachine,
                  ),
                ),
              ),
            ],
            bottom: wide ? segmentBar : null,
          ),
          if (!wide)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              decoration: BoxDecoration(
                color: c.glassSubtle,
                border: Border(bottom: BorderSide(color: c.hairline)),
              ),
              child: segmentBar,
            ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}
