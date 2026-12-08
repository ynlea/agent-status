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
import '../widgets/common/smooth_scroll.dart';
import '../widgets/mcp/mcp_calls_tab.dart';
import '../widgets/mcp/mcp_clients_tab.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/mcp/mcp_projects_tab.dart';
import '../widgets/mcp/mcp_services_tab.dart';
import '../widgets/mcp/mcp_settings_sheet.dart';

/// 轻芽多设备 MCP 网关主页面（极简重构版）：
/// - 顶栏统一选定当前设备 + 同步 + 「设置」抽屉（密钥、令牌、端口、全设备总览）
/// - 主导航收口为 4 个贴近直觉的视图：服务 / 客户端 / 项目 / 调用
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

    // 首次加载完设备列表后自动拉取当前设备的详情
    if (activeMachine != null &&
        _loadedDetailId != activeMachine.machineId &&
        mcpState.detailFor(activeMachine.machineId) == null) {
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

    final globalCount = mcpState.config?.upstreams.length ?? 0;
    final localCount = activeMachine == null
        ? 0
        : (mcpState.detailFor(activeMachine.machineId)?.override.localUpstreams.length ??
            0);
    final serviceTotal = globalCount + localCount;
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
          onJumpToClients: () {
            ref.read(mcpGatewayTabProvider.notifier).state = 1;
            if (_scrollCtrl.hasClients) _scrollCtrl.jumpTo(0);
          },
        ),
    };

    final listContent = ListView(
      controller: _scrollCtrl,
      physics: qingyaScrollPhysics(alwaysScrollable: true),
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
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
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
          ),
          const SizedBox(height: 12),
        ],
        if (mcpState.loading && !mcpState.initialized)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 64),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          )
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
              constraints: const BoxConstraints(maxWidth: 1120),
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

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '网关',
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
              if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.sync_rounded,
                  tooltip: activeMachine?.online == true ? '立即同步配置' : '刷新',
                  loading: mcpState.loading || mcpState.busyHint != null,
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
