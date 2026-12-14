import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/prefs/active_connection.dart';
import '../../data/repo/mcp_repository.dart';
import '../../data/repo/skill_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/header_device_menu.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/mcp/mcp_projects_tab.dart';
import '../widgets/workspace/workspace_master_detail.dart';
import '../widgets/workspace/workspace_navigation.dart';

/// 合并后的工作区「项目」页面（同时管理 MCP 项目专属服务与项目级技能）：
/// - 复用同一份工作区项目清单与各设备目录映射，新建或编辑路径两侧互通
/// - 每张项目卡分区展示专属工具服务与项目级技能，共享落盘目录去重提示
class ProjectsPage extends ConsumerStatefulWidget {
  const ProjectsPage({
    super.key,
    this.initialMachineId,
    this.managedByShell = false,
  });

  final String? initialMachineId;
  final bool managedByShell;

  @override
  ConsumerState<ProjectsPage> createState() => _ProjectsPageState();
}

class _ProjectsPageState extends ConsumerState<ProjectsPage> {
  final _scrollCtrl = QingyaScrollController();
  String _hydratedMachineId = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final initMid = widget.initialMachineId?.trim();
      if (initMid != null && initMid.isNotEmpty) {
        syncWorkspaceMachineSelection(ref, initMid);
      }
      unawaited(ref.read(mcpGatewayRepositoryProvider.notifier).ensureInitialized());
      unawaited(ref.read(skillRepositoryProvider.notifier).ensureInitialized());
    });
  }

  @override
  void didUpdateWidget(covariant ProjectsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextMid = widget.initialMachineId?.trim();
    if (nextMid != null &&
        nextMid.isNotEmpty &&
        nextMid != oldWidget.initialMachineId?.trim()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        syncWorkspaceMachineSelection(ref, nextMid);
      });
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshAll(WorkspaceMachineItem? machine) async {
    final mcpRepo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final skillRepo = ref.read(skillRepositoryProvider.notifier);
    await Future.wait<void>([
      mcpRepo.refreshAll(),
      skillRepo.refreshAll(),
    ]);
    if (machine != null) {
      await mcpRepo.loadMachineDetail(machine.machineId, silent: true);
    }
  }

  Future<void> _openCreateProject(WorkspaceMachineItem? selected) async {
    await openAndSaveWorkspaceProjectEditor(
      context,
      ref,
      machineId: selected?.machineId ?? '',
      machineName: selected?.displayName ?? '',
    );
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
    final wide = isWideLayout(context);
    final conn = ref.watch(activeConnectionProvider);
    final isLocalMode = conn.isLocalMode;
    final statusConnected = ref.watch(
      statusRepositoryProvider.select((s) => s.connected),
    );
    ref.watch(
      statusRepositoryProvider.select((s) => s.machinesWorkspaceSignature),
    );
    final statusSnap = ref.read(statusRepositoryProvider);
    final statusMachines = statusSnap.machines;
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final skillState = ref.watch(skillRepositoryProvider);
    final selectedMcpId = ref.watch(mcpSelectedMachineIdProvider);
    final selectedSkillId = ref.watch(skillSelectedMachineIdProvider);

    final machines = collectWorkspaceMachines(
      statusMachines: statusMachines,
      mcpState: mcpState,
      skillState: skillState,
      restrictToStatusMachines:
          !conn.demoMode && statusSnap.authoritativeMachineIds != null,
      filterByStatusMachines: !conn.demoMode,
    );
    final selected = resolveWorkspaceMachine(
      machines,
      selectedMcpId: selectedMcpId,
      selectedSkillId: selectedSkillId,
      connection: conn,
    );

    if (selected != null &&
        !mcpState.machineDetails.containsKey(selected.machineId) &&
        _hydratedMachineId != selected.machineId) {
      _hydratedMachineId = selected.machineId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(
          ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .loadMachineDetail(selected.machineId, silent: true),
        );
      });
    }

    final busy = mcpState.busyHint != null || skillState.busyHint != null;
    final busyHint = mcpState.busyHint ?? skillState.busyHint;
    final loading = !mcpState.initialized && mcpState.loading;

    final deviceMenu = (!isLocalMode && selected != null && machines.isNotEmpty)
        ? QingyaHeaderDeviceMenu(
            items: [
              for (final m in machines)
                QingyaHeaderDeviceItem(
                  id: m.machineId,
                  name: m.displayName,
                  online: m.online,
                  statusColor: !m.online
                      ? c.offline
                      : ((m.skillMachine?.hasConflicts ?? false)
                          ? c.confirm
                          : c.done),
                  subtitle: !m.online
                      ? '离线'
                      : [
                          if (m.mcpMachine?.summary.isRunning == true) '网关运行中',
                          if (m.skillMachine != null)
                            '${m.skillMachine!.managedSkillCount} 技能',
                        ].join(' · '),
                ),
            ],
            selectedId: selected.machineId,
            compact: !wide,
            onSelect: (mid) => syncWorkspaceMachineSelection(ref, mid),
          )
        : null;

    final hPad = qingyaHorizontalPadding(context);
    final disconnectBanner = QingyaDisconnectBanner(
      connected: statusConnected,
      error: mcpState.error ?? skillState.error,
      connection: conn,
      onRetry: () => unawaited(_refreshAll(selected)),
    );
    final busyBanner = busyHint != null
        ? Container(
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
                    busyHint,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: c.primary,
                    ),
                  ),
                ),
              ],
            ),
          )
        : null;

    final bodyContent = LayoutBuilder(
      builder: (context, constraints) {
        final availableContentW =
            (constraints.maxWidth - hPad * 2).clamp(0.0, kQingyaFluidMaxWidth);
        final useMasterDetail =
            wide && availableContentW >= kQingyaMasterDetailMinWidth;

        // 桌面宽屏：主从双栏（左侧项目列表 + 右侧常驻项目配置工作区）
        if (useMasterDetail) {
          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: kQingyaSettingsSplitMaxWidth,
              ),
              child: Padding(
                padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    disconnectBanner,
                    if (busyBanner != null) busyBanner,
                    Expanded(
                      child: loading
                          ? const SingleChildScrollView(
                              child: KeyedSubtree(
                                key: ValueKey('projects-loading'),
                                child: QingyaListSkeleton(
                                  itemCount: 3,
                                  showMetricsStrip: false,
                                ),
                              ),
                            )
                          : KeyedSubtree(
                              key: ValueKey(
                                'projects-content-${selected?.machineId ?? 'none'}',
                              ),
                              child: McpProjectsTab(
                                state: mcpState,
                                machine: selected?.toMcpOverviewFallback(),
                                onCreateProject: () =>
                                    unawaited(_openCreateProject(selected)),
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        // 窄屏与移动端：保留纵向卡片流与下拉刷新
        final sections = <Widget>[
          disconnectBanner,
          busyBanner ?? const SizedBox.shrink(),
          QingyaFadeThroughSwitcher(
            child: loading
                ? const KeyedSubtree(
                    key: ValueKey('projects-loading'),
                    child: QingyaListSkeleton(
                      itemCount: 3,
                      showMetricsStrip: false,
                    ),
                  )
                : KeyedSubtree(
                    key: ValueKey(
                      'projects-content-${selected?.machineId ?? 'none'}',
                    ),
                    child: McpProjectsTab(
                      state: mcpState,
                      machine: selected?.toMcpOverviewFallback(),
                      onCreateProject: () =>
                          unawaited(_openCreateProject(selected)),
                    ),
                  ),
          ),
        ];

        final listContent = ListView.builder(
          controller: _scrollCtrl,
          physics: qingyaScrollPhysics(alwaysScrollable: true),
          cacheExtent: kQingyaScrollCacheExtent,
          padding: EdgeInsets.fromLTRB(
            hPad,
            wide ? 16 : 12,
            hPad,
            wide ? 40 : MediaQuery.paddingOf(context).bottom + 32,
          ),
          itemCount: sections.length,
          itemBuilder: (context, index) => sections[index],
        );

        return wide
            ? listContent
            : QingyaRefreshIndicator(
                onRefresh: () => _refreshAll(selected),
                child: listContent,
              );
      },
    );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '项目覆写',
            loading: wide && (loading || busy),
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
            actions: [
              if (wide && isMcpDesktopEditMode(context))
                QingyaHeaderActionPill(
                  label: '新建项目',
                  icon: Icons.add_rounded,
                  primary: true,
                  onTap: busy
                      ? null
                      : () => unawaited(_openCreateProject(selected)),
                ),
              if (deviceMenu != null) deviceMenu,
              QingyaHeaderIconButton(
                icon: Icons.refresh_rounded,
                tooltip: '刷新状态',
                loading: loading || busy,
                onTap: () => unawaited(_refreshAll(selected)),
              ),
            ],
          ),
          Expanded(child: bodyContent),
        ],
      ),
    );
  }
}
