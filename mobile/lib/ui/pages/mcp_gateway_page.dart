import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/mcp_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/mcp/mcp_calls_tab.dart';
import '../widgets/mcp/mcp_clients_tab.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/mcp/mcp_device_override_tab.dart';
import '../widgets/mcp/mcp_overview_tab.dart';
import '../widgets/mcp/mcp_services_tab.dart';

/// 轻芽原生多设备 MCP 网关主页面（Phase 1 + Phase 2 完整管理视图）。
///
/// 5 大清晰分区：
/// 0. 总览与设备
/// 1. 全局服务与项目
/// 2. 单机覆写与休眠
/// 3. 客户端接入与回滚
/// 4. 调用记录与试跑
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

  static const _tabs = <(int, String)>[
    (0, '总览与设备'),
    (1, '全局服务与项目'),
    (2, '单机覆写与休眠'),
    (3, '客户端接入与回滚'),
    (4, '调用记录与试跑'),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final initMid = widget.initialMachineId?.trim();
      if (initMid != null && initMid.isNotEmpty) {
        ref.read(mcpSelectedMachineIdProvider.notifier).state = initMid;
      }
      unawaited(ref.read(mcpGatewayRepositoryProvider.notifier).ensureInitialized());
      if (initMid != null && initMid.isNotEmpty) {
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
        ref.read(mcpSelectedMachineIdProvider.notifier).state = nextMid;
        unawaited(
          ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .loadMachineDetail(nextMid, silent: true),
        );
      });
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    await repo.refreshAll();
    final mid = ref.read(mcpSelectedMachineIdProvider);
    if (mid != null && mid.isNotEmpty) {
      await repo.loadMachineDetail(mid, silent: true);
    }
  }

  void _selectMachine(String machineId) {
    ref.read(mcpSelectedMachineIdProvider.notifier).state = machineId;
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
    final tabIndex = ref.watch(mcpGatewayTabProvider).clamp(0, 4);
    final selectedMachineId = ref.watch(mcpSelectedMachineIdProvider);

    final segmentBar = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SegmentedToggle<int>(
        compact: !wide,
        value: tabIndex,
        options: _tabs,
        onChanged: (idx) {
          ref.read(mcpGatewayTabProvider.notifier).state = idx;
          if (_scrollCtrl.hasClients) {
            _scrollCtrl.jumpTo(0);
          }
          if (idx == 4 && mcpState.callsPage == null) {
            unawaited(ref.read(mcpGatewayRepositoryProvider.notifier).loadCalls());
          }
        },
      ),
    );

    Widget buildTabBody() {
      switch (tabIndex) {
        case 1:
          return McpServicesTab(
            state: mcpState,
            selectedMachineId: selectedMachineId,
          );
        case 2:
          return McpDeviceOverrideTab(
            state: mcpState,
            selectedMachineId: selectedMachineId,
            onSelectMachine: _selectMachine,
          );
        case 3:
          return McpClientsTab(
            state: mcpState,
            selectedMachineId: selectedMachineId,
            onSelectMachine: _selectMachine,
          );
        case 4:
          return McpCallsTab(
            state: mcpState,
            selectedMachineId: selectedMachineId,
          );
        case 0:
        default:
          return McpOverviewTab(
            state: mcpState,
            selectedMachineId: selectedMachineId,
            onSelectMachine: _selectMachine,
            onJumpToDeviceTab: (mid) {
              _selectMachine(mid);
              ref.read(mcpGatewayTabProvider.notifier).state = 2;
            },
          );
      }
    }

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
          onRetry: _refresh,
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
          const SizedBox(height: 14),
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
              child: buildTabBody(),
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
            onRefresh: _refresh,
            child: listContent,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: 'MCP 网关',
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
            titleTrailing: wide && mcpState.config != null
                ? McpTagPill(
                    label: 'v${mcpState.config!.version}',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                    mono: true,
                  )
                : null,
            actions: [
              if (wide)
                QingyaHeaderIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: '刷新',
                  loading: mcpState.loading || mcpState.busyHint != null,
                  onTap: _refresh,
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
