import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/models/skill_models.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/repo/mcp_repository.dart';
import '../../data/repo/skill_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/header_device_menu.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/skills/skill_common_widgets.dart';
import '../widgets/skills/skill_import_wizard.dart';
import '../widgets/skills/skills_discover_tab.dart';
import '../widgets/skills/skills_library_tab.dart';
import '../widgets/workspace/workspace_fleet_bar.dart';
import '../widgets/workspace/workspace_navigation.dart';

/// 轻芽多设备技能管理主页面（与 MCP 网关 1:1 视觉与版心规范对齐）：
/// - 统一流式大屏版心（`kQingyaFluidMaxWidth`）与通用顶栏右侧 `QingyaHeaderDeviceMenu` 设备切换器
/// - 桌面端由侧边栏「技能管理」分组直达 3 大子页（技能库 / 发现安装 / 代理目录）
/// - 手机端推入 `/mobile-skills`，顶部单行等高顶栏，分段切换条自然下沉至内容区顶部
class SkillsPage extends ConsumerStatefulWidget {
  const SkillsPage({
    super.key,
    this.initialMachineId,
    this.initialTab,
    this.managedByShell = false,
  });

  final String? initialMachineId;
  final int? initialTab;
  final bool managedByShell;

  @override
  ConsumerState<SkillsPage> createState() => _SkillsPageState();
}

class _SkillsPageState extends ConsumerState<SkillsPage> {
  final _scrollCtrl = QingyaScrollController();
  int _lastTab = kSkillTabLibrary;
  bool _reverseTab = false;

  SkillMachineStatus? _resolveSelectedMachine(
    List<SkillMachineStatus> machines,
    String? selectedId,
    ActiveConnection conn,
  ) {
    if (machines.isEmpty) return null;
    if (conn.isLocalMode && conn.localMachineId.trim().isNotEmpty) {
      final localId = conn.localMachineId.trim();
      for (final m in machines) {
        if (m.machineId == localId) return m;
      }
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
        if (widget.initialTab == kSkillTabAgents) {
          navigateToAgents(context, ref, machineId: initMid);
          return;
        }
        ref.read(skillTabProvider.notifier).state =
            widget.initialTab!.clamp(kSkillTabLibrary, kSkillTabDiscover);
      }
      unawaited(ref.read(skillRepositoryProvider.notifier).ensureInitialized());
    });
  }

  @override
  void didUpdateWidget(covariant SkillsPage oldWidget) {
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
    if (widget.initialTab != null &&
        widget.initialTab != oldWidget.initialTab) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _switchTab(widget.initialTab!);
      });
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _selectMachine(String machineId) {
    final trimmed = machineId.trim();
    if (trimmed.isEmpty) return;
    syncWorkspaceMachineSelection(ref, trimmed);
  }

  void _switchTab(int tab) {
    if (tab == kSkillTabAgents) {
      navigateToAgents(
        context,
        ref,
        machineId: ref.read(skillSelectedMachineIdProvider),
      );
      return;
    }
    final next = tab.clamp(kSkillTabLibrary, kSkillTabDiscover);
    if (next != _lastTab) {
      _reverseTab = next < _lastTab;
      _lastTab = next;
    }
    ref.read(skillTabProvider.notifier).state = next;
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.jumpTo(0);
    }
  }

  Future<void> _openImportWizard(SkillMachineStatus machine) async {
    final res = await showSkillImportWizardDialog(
      context,
      machineId: machine.machineId,
      machineName: machine.displayName,
    );
    if (!mounted || res == null) return;
    final parts = <String>[
      if (res.created > 0) '新增 ${res.created} 项',
      if (res.updated > 0) '更新 ${res.updated} 项',
      if (res.relinked > 0) '回链 ${res.relinked} 处',
      if (res.conflict > 0) '冲突跳过 ${res.conflict} 项',
      if (res.failed > 0) '失败 ${res.failed} 项',
      if (res.skipped > res.conflict + res.failed)
        '跳过 ${res.skipped - res.conflict - res.failed} 项',
    ];
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            parts.isEmpty ? '导入已完成' : '导入完成：${parts.join('，')}',
          ),
        ),
      );
  }

  Future<void> _handleCheckUpdates() async {
    final res = await ref.read(skillRepositoryProvider.notifier).checkUpdates();
    if (!mounted || res == null) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            res.updatesFound > 0
                ? '检查完成：发现 ${res.updatesFound} 个技能有可用更新'
                : '已检查 ${res.checkedCount} 个技能，均为最新版本',
          ),
        ),
      );
  }

  Color _machineDotColor(QingyaPalette c, SkillMachineStatus m) {
    if (!m.online) return c.offline;
    if (m.hasConflicts || m.syncState == kSkillSyncStateError) return c.confirm;
    if (m.isPending) return c.working;
    return c.done;
  }

  String _machineSubtitle(SkillMachineStatus m) {
    if (!m.online) return '离线';
    final parts = <String>[
      skillSyncStateLabel(m.syncState),
      '${m.managedSkillCount} 技能',
      if (m.hasConflicts) '${m.conflictCount} 冲突',
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final skillState = ref.watch(skillRepositoryProvider);
    final statusConnected = ref.watch(
      statusRepositoryProvider.select((s) => s.connected),
    );
    ref.watch(
      statusRepositoryProvider.select((s) => s.machinesWorkspaceSignature),
    );
    final statusSnap = ref.read(statusRepositoryProvider);
    final statusMachines = statusSnap.machines;
    final repo = ref.read(skillRepositoryProvider.notifier);
    final tabIndex =
        ref.watch(skillTabProvider).clamp(kSkillTabLibrary, kSkillTabDiscover);
    if (tabIndex != _lastTab) {
      _reverseTab = tabIndex < _lastTab;
      _lastTab = tabIndex;
    }
    final selectedId = ref.watch(skillSelectedMachineIdProvider);

    final conn = ref.watch(activeConnectionProvider);
    final isLocalMode = conn.isLocalMode;
    final machines = collectKnownSkillMachines(
      skillState,
      statusMachines,
      restrictToStatusMachines:
          !conn.demoMode && statusSnap.authoritativeMachineIds != null,
      filterByStatusMachines: !conn.demoMode,
    );
    final selectedMachine = _resolveSelectedMachine(machines, selectedId, conn);
    final busy = skillState.busyHint != null;

    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final scopeId = ref.watch(workspaceScopeMachineIdProvider);
    final wsMachines = (wide && !isLocalMode)
        ? collectWorkspaceMachines(
            statusMachines: statusMachines,
            mcpState: mcpState,
            skillState: skillState,
            restrictToStatusMachines:
                !conn.demoMode && statusSnap.authoritativeMachineIds != null,
            filterByStatusMachines: !conn.demoMode,
          )
        : const <WorkspaceMachineItem>[];
    final isSingleFocus =
        !isLocalMode && scopeId.isNotEmpty && scopeId != kWorkspaceScopeAll;
    final fleetBar = (wide && !isLocalMode && wsMachines.isNotEmpty)
        ? WorkspaceFleetScopeBar(
            machines: wsMachines,
            selectedScopeId: isSingleFocus ? scopeId : kWorkspaceScopeAll,
            mcpState: mcpState,
            skillState: skillState,
            onSelectScope: (next) => syncWorkspaceMachineSelection(ref, next),
          )
        : null;

    final deviceMenu = (!wide &&
            !isLocalMode &&
            selectedMachine != null &&
            machines.isNotEmpty)
        ? QingyaHeaderDeviceMenu(
            items: [
              for (final m in machines)
                QingyaHeaderDeviceItem(
                  id: m.machineId,
                  name: m.displayName,
                  online: m.online,
                  statusColor: _machineDotColor(c, m),
                  subtitle: _machineSubtitle(m),
                  suffix: m.configVersion > 0 ? 'v${m.configVersion}' : '',
                  hasBadge: m.hasConflicts || m.isPending,
                  badgeColor: m.hasConflicts ? c.confirm : c.working,
                ),
            ],
            selectedId: selectedMachine.machineId,
            compact: !wide,
            onSelect: _selectMachine,
          )
        : null;

    final desktopEdit = isSkillDesktopEditMode(context);
    final segmentBar = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SegmentedToggle<int>(
        compact: !wide,
        value: tabIndex,
        options: const [
          (kSkillTabLibrary, '我的技能'),
          (kSkillTabDiscover, '发现市场'),
        ],
        onChanged: _switchTab,
      ),
    );

    final tabBody = switch (tabIndex) {
      kSkillTabDiscover => SkillsDiscoverTab(
          state: skillState,
          machines: machines,
          selectedMachine: selectedMachine,
        ),
      _ => SkillsLibraryTab(
          state: skillState,
          machine: selectedMachine,
          onOpenAddSkill: desktopEdit
              ? () => unawaited(
                    showAddSkillSheet(
                      context,
                      machines: machines,
                      selectedMachine: selectedMachine,
                    ),
                  )
              : null,
          onOpenImport: (selectedMachine != null && selectedMachine.online)
              ? () => unawaited(_openImportWizard(selectedMachine))
              : null,
          onJumpToDiscover: () => _switchTab(kSkillTabDiscover),
        ),
    };

    final hPad = qingyaHorizontalPadding(context);
    // 固定各槽位数量与顺序，避免 busyHint 显隐导致 ListView.builder 索引偏移、意外卸载子页并中断异步弹窗
    final sections = <Widget>[
      QingyaDisconnectBanner(
        connected: statusConnected,
        error: skillState.error,
        onRetry: () => unawaited(repo.refreshAll()),
      ),
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: segmentBar,
      ),
      if (skillState.busyHint != null)
        Container(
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
                  skillState.busyHint!,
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
      else
        const SizedBox.shrink(),
      if (skillState.loading && !skillState.initialized)
        const QingyaListSkeleton(itemCount: 4, showMetricsStrip: false)
      else
        QingyaSharedAxisSwitcher(
          reverse: _reverseTab,
          child: KeyedSubtree(
            key: ValueKey('skills_tab_$tabIndex'),
            child: tabBody,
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

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
              child: listContent,
            ),
          )
        : QingyaRefreshIndicator(
            onRefresh: () => repo.refreshAll(),
            child: listContent,
          );

    const headerTitle = 'SKILL 库';

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: headerTitle,
            loading: wide && (skillState.loading || busy),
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
              if (wide && desktopEdit)
                QingyaHeaderActionPill(
                  label: '添加技能',
                  icon: Icons.add_rounded,
                  primary: true,
                  onTap: busy
                      ? null
                      : () => unawaited(
                            showAddSkillSheet(
                              context,
                              machines: machines,
                              selectedMachine: selectedMachine,
                            ),
                          ),
                ),
              if (wide &&
                  desktopEdit &&
                  tabIndex == kSkillTabLibrary &&
                  selectedMachine != null &&
                  selectedMachine.online)
                QingyaHeaderActionPill(
                  label: '一键导入',
                  icon: Icons.auto_fix_high_rounded,
                  onTap: busy
                      ? null
                      : () => unawaited(_openImportWizard(selectedMachine)),
                ),
              if (wide && desktopEdit && tabIndex == kSkillTabLibrary)
                QingyaHeaderActionPill(
                  label: '检查更新',
                  icon: Icons.system_update_alt_rounded,
                  onTap: busy ? null : () => unawaited(_handleCheckUpdates()),
                ),
              if (deviceMenu != null) deviceMenu,
              QingyaHeaderIconButton(
                icon: Icons.refresh_rounded,
                tooltip: '刷新状态',
                loading: skillState.loading || busy,
                onTap: () => unawaited(repo.refreshAll()),
              ),
              QingyaHeaderIconButton(
                icon: Icons.tune_rounded,
                tooltip: '技能设置',
                onTap: () => navigateToSkillSettings(context),
              ),
            ],
            bottom: fleetBar,
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}
