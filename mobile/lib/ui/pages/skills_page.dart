import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/models/skill_models.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/repo/skill_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/header_device_menu.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/skills/skill_common_widgets.dart';
import '../widgets/skills/skill_import_wizard.dart';
import '../widgets/skills/skills_agents_tab.dart';
import '../widgets/skills/skills_discover_tab.dart';
import '../widgets/skills/skills_library_tab.dart';

/// 轻芽多设备技能管理主页面（与 MCP 网关 1:1 视觉与版心规范对齐）：
/// - 统一 `maxWidth: 1360` 版心与通用顶栏右侧 `QingyaHeaderDeviceMenu` 设备切换器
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
        ref.read(skillSelectedMachineIdProvider.notifier).state = initMid;
      }
      if (widget.initialTab != null) {
        ref.read(skillTabProvider.notifier).state =
            widget.initialTab!.clamp(kSkillTabLibrary, kSkillTabAgents);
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
        ref.read(skillSelectedMachineIdProvider.notifier).state = nextMid;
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
    ref.read(skillSelectedMachineIdProvider.notifier).state = trimmed;
  }

  void _switchTab(int tab) {
    ref.read(skillTabProvider.notifier).state =
        tab.clamp(kSkillTabLibrary, kSkillTabAgents);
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
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            '导入完成：新增 ${res.created} 项，回链 ${res.relinked} 处',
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
    final statusSnap = ref.watch(statusRepositoryProvider);
    final repo = ref.read(skillRepositoryProvider.notifier);
    final tabIndex =
        ref.watch(skillTabProvider).clamp(kSkillTabLibrary, kSkillTabAgents);
    final selectedId = ref.watch(skillSelectedMachineIdProvider);

    final conn = ref.watch(activeConnectionProvider);
    final isLocalMode = conn.isLocalMode;
    final machines = collectKnownSkillMachines(skillState, statusSnap.machines);
    final selectedMachine = _resolveSelectedMachine(machines, selectedId, conn);
    final busy = skillState.busyHint != null;

    final deviceMenu = (!isLocalMode &&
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

    final showSegmentBar = !wide || !widget.managedByShell;
    final segmentBar = showSegmentBar
        ? SegmentedToggle<int>(
            compact: !wide,
            value: tabIndex,
            options: const [
              (kSkillTabLibrary, '技能库'),
              (kSkillTabDiscover, '发现安装'),
              (kSkillTabAgents, '代理目录'),
            ],
            onChanged: _switchTab,
          )
        : null;

    final tabBody = switch (tabIndex) {
      kSkillTabDiscover => SkillsDiscoverTab(
          state: skillState,
          machines: machines,
          selectedMachine: selectedMachine,
        ),
      kSkillTabAgents => SkillsAgentsTab(
          state: skillState,
          machine: selectedMachine,
        ),
      _ => SkillsLibraryTab(
          state: skillState,
          machine: selectedMachine,
          onOpenImport: (selectedMachine != null && selectedMachine.online)
              ? () => unawaited(_openImportWizard(selectedMachine))
              : null,
          onJumpToDiscover: () => _switchTab(kSkillTabDiscover),
        ),
    };

    final listContent = SingleChildScrollView(
      controller: _scrollCtrl,
      physics: qingyaScrollPhysics(alwaysScrollable: true),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 16,
        wide ? 16 : 12,
        wide ? 24 : 16,
        wide ? 40 : MediaQuery.paddingOf(context).bottom + 32,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          QingyaDisconnectBanner(
            connected: statusSnap.connected,
            error: skillState.error,
            onRetry: () => unawaited(repo.refreshAll()),
          ),
          if (!wide && segmentBar != null) ...[
            segmentBar,
            const SizedBox(height: 12),
          ],
          if (skillState.busyHint != null) ...[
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
            ),
          ],
          if (skillState.loading && !skillState.initialized)
            const QingyaListSkeleton(itemCount: 4, showMetricsStrip: false)
          else
            QingyaFadeSwitcher(
              child: KeyedSubtree(
                key: ValueKey('skills_tab_$tabIndex'),
                child: tabBody,
              ),
            ),
        ],
      ),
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
            onRefresh: () => repo.refreshAll(),
            child: listContent,
          );

    final headerTitle = (wide && widget.managedByShell)
        ? switch (tabIndex) {
            kSkillTabDiscover => '发现安装',
            kSkillTabAgents => '代理目录',
            _ => '技能库',
          }
        : '技能管理';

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
              if (wide &&
                  tabIndex == kSkillTabLibrary &&
                  selectedMachine != null &&
                  selectedMachine.online)
                QingyaHeaderActionPill(
                  label: '一键导入',
                  icon: Icons.auto_fix_high_rounded,
                  primary: true,
                  onTap: busy
                      ? null
                      : () => unawaited(_openImportWizard(selectedMachine)),
                ),
              if (wide && tabIndex == kSkillTabLibrary)
                QingyaHeaderActionPill(
                  label: '检查更新',
                  icon: Icons.system_update_alt_rounded,
                  onTap: busy ? null : () => unawaited(_handleCheckUpdates()),
                ),
              if (wide &&
                  tabIndex == kSkillTabAgents &&
                  selectedMachine != null &&
                  selectedMachine.online) ...[
                QingyaHeaderActionPill(
                  label: '重新扫描',
                  icon: Icons.radar_rounded,
                  primary: true,
                  onTap: busy
                      ? null
                      : () => unawaited(
                            repo.scanMachine(selectedMachine.machineId),
                          ),
                ),
                QingyaHeaderActionPill(
                  label: '快照回滚',
                  icon: Icons.history_rounded,
                  onTap: () => unawaited(
                    showSkillSnapshotsSheet(
                      context,
                      ref,
                      machineId: selectedMachine.machineId,
                      machineName: selectedMachine.displayName,
                    ),
                  ),
                ),
              ],
              if (deviceMenu != null) deviceMenu,
              QingyaHeaderIconButton(
                icon: Icons.sync_rounded,
                tooltip: '触发同步',
                loading: skillState.loading || busy,
                onTap: () => unawaited(
                  repo.triggerSync(
                    machineId: selectedMachine?.machineId ?? '',
                  ),
                ),
              ),
              QingyaHeaderIconButton(
                icon: Icons.tune_rounded,
                tooltip: '技能设置',
                onTap: () => navigateToSkillSettings(context),
              ),
            ],
            bottom: (wide && !widget.managedByShell) ? segmentBar : null,
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}
