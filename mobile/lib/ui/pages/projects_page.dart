import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/models/skill_models.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/repo/mcp_repository.dart';
import '../../data/repo/skill_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/mcp_models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/header_device_menu.dart';
import '../widgets/common/qingya_form_widgets.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/mcp/mcp_projects_tab.dart';
import '../widgets/workspace/workspace_fleet_bar.dart';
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
  final _searchCtrl = TextEditingController();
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
    _searchCtrl.dispose();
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

    final scopeId = ref.watch(workspaceScopeMachineIdProvider);
    final isSingleFocus =
        !isLocalMode && scopeId.isNotEmpty && scopeId != kWorkspaceScopeAll;
    final focusedMachine = isSingleFocus
        ? machines.where((m) => m.machineId == scopeId).firstOrNull
        : null;
    final fleetBar = (wide && !isLocalMode && machines.isNotEmpty)
        ? WorkspaceFleetScopeBar(
            machines: machines,
            selectedScopeId: isSingleFocus ? scopeId : kWorkspaceScopeAll,
            mcpState: mcpState,
            skillState: skillState,
            onSelectScope: (next) => syncWorkspaceMachineSelection(ref, next),
          )
        : null;

    final deviceMenu = (!wide && !isLocalMode && selected != null && machines.isNotEmpty)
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
        // 桌面宽屏：参考 demo 的简洁「项目覆写规则表」，点击任意行滑出右侧详情抽屉
        if (wide) {
          final targetMachine = focusedMachine ?? selected;
          final activeMid = isSingleFocus ? scopeId : '';
          final projects = mcpState.config?.projects ?? const <MCPProject>[];
          final query = _searchCtrl.text.trim().toLowerCase();
          final filteredProjects = projects.where((p) {
            if (query.isEmpty) return true;
            if (p.name.toLowerCase().contains(query) ||
                p.id.toLowerCase().contains(query) ||
                p.description.toLowerCase().contains(query)) {
              return true;
            }
            for (final ov in mcpState.config?.deviceOverrides ??
                const <MCPDeviceOverride>[]) {
              final root = ov.projectRoots[p.id] ?? '';
              if (root.toLowerCase().contains(query)) return true;
            }
            return false;
          }).toList()
            ..sort((a, b) => a.name.compareTo(b.name));

          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: kQingyaFluidMaxWidth,
              ),
              child: SingleChildScrollView(
                controller: _scrollCtrl,
                physics: qingyaScrollPhysics(alwaysScrollable: true),
                padding: EdgeInsets.fromLTRB(hPad, 14, hPad, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    disconnectBanner,
                    if (busyBanner != null) busyBanner,
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        color: c.card,
                        borderRadius: BorderRadius.circular(QingyaRadius.md),
                        border: Border.all(color: c.hairline),
                        boxShadow: c.cardShadow,
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 34,
                            height: 34,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: c.primarySoft,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.sm),
                            ),
                            child: Icon(
                              Icons.folder_special_outlined,
                              size: 18,
                              color: c.primary,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '按项目目录覆写 MCP 与 SKILL',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '代理进入匹配目录时自动合并项目专属服务、禁用工具与项目级技能，优先级高于全局基线与单机覆写。',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        SizedBox(
                          width: 240,
                          height: 32,
                          child: TextField(
                            controller: _searchCtrl,
                            onChanged: (_) => setState(() {}),
                            style: TextStyle(
                              fontSize: 12.5,
                              color: c.textPrimary,
                            ),
                            decoration: InputDecoration(
                              hintText: '搜索项目名称或目录路径…',
                              hintStyle: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                              prefixIcon: Icon(
                                Icons.search_rounded,
                                size: 15,
                                color: c.textTertiary,
                              ),
                              prefixIconConstraints: const BoxConstraints(
                                minWidth: 32,
                                minHeight: 32,
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              filled: true,
                              fillColor: c.card,
                              enabledBorder: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                                borderSide: BorderSide(color: c.hairline),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                                borderSide: BorderSide(color: c.primary),
                              ),
                            ),
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${filteredProjects.length} 项项目规则',
                          style: TextStyle(
                            fontSize: 12,
                            color: c.textTertiary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (loading)
                      const QingyaListSkeleton(
                        itemCount: 3,
                        showMetricsStrip: false,
                      )
                    else
                      _buildDesktopProjectsTable(
                        c,
                        projects: filteredProjects,
                        machines: machines,
                        activeMachineId: activeMid,
                        targetMachine: targetMachine,
                        mcpState: mcpState,
                        skillState: skillState,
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
            bottom: fleetBar,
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

  Widget _buildDesktopProjectsTable(
    QingyaPalette c, {
    required List<MCPProject> projects,
    required List<WorkspaceMachineItem> machines,
    required String activeMachineId,
    required WorkspaceMachineItem? targetMachine,
    required McpGatewayState mcpState,
    required SkillState skillState,
  }) {
    final nameById = <String, String>{
      for (final m in machines) m.machineId: m.displayName,
    };

    if (projects.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 24),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(color: c.hairline),
          boxShadow: c.cardShadow,
        ),
        child: Center(
          child: Text(
            '暂无匹配的项目覆写规则，点击右上角「新建项目」即可添加。',
            style: TextStyle(fontSize: 13, color: c.textSecondary),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
        boxShadow: c.cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final tableW =
              constraints.maxWidth > 760 ? constraints.maxWidth : 760.0;
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: tableW,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 11,
                    ),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle.withValues(
                        alpha: c.isDark ? 0.55 : 0.72,
                      ),
                      border: Border(bottom: BorderSide(color: c.hairline)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 4,
                          child: Text(
                            '项目 / 目录路径',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            '生效设备',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 3,
                          child: Text(
                            '额外启用 (+)',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            '强制禁用 (-)',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 72,
                          child: Text(
                            '操作',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  for (var i = 0; i < projects.length; i++) ...[
                    if (i > 0) Divider(height: 1, color: c.divider),
                    _buildProjectRuleRow(
                      c,
                      project: projects[i],
                      nameById: nameById,
                      activeMachineId: activeMachineId,
                      targetMachine: targetMachine,
                      mcpState: mcpState,
                      skillState: skillState,
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildProjectRuleRow(
    QingyaPalette c, {
    required MCPProject project,
    required Map<String, String> nameById,
    required String activeMachineId,
    required WorkspaceMachineItem? targetMachine,
    required McpGatewayState mcpState,
    required SkillState skillState,
  }) {
    final mappedEntries = <(String, String)>[];
    for (final ov in mcpState.config?.deviceOverrides ??
        const <MCPDeviceOverride>[]) {
      final root = (ov.projectRoots[project.id] ?? '').trim();
      if (root.isNotEmpty) {
        mappedEntries.add((ov.machineId, root));
      }
    }

    final activeRoot = activeMachineId.isNotEmpty
        ? mappedEntries
            .where((e) => e.$1 == activeMachineId)
            .map((e) => e.$2)
            .firstOrNull
        : (mappedEntries.isNotEmpty ? mappedEntries.first.$2 : null);

    final pathLabel = (activeRoot != null && activeRoot.isNotEmpty)
        ? activeRoot
        : (project.description.trim().isNotEmpty
            ? project.description.trim()
            : '尚未映射本地目录');

    final deviceScopeLabel = mappedEntries.isEmpty
        ? '未映射目录'
        : (mappedEntries.length == 1
            ? (nameById[mappedEntries.first.$1] ?? mappedEntries.first.$1)
            : '${mappedEntries.length} 台设备已映射');

    final projSkills = skillState.skills
        .where(
          (s) =>
              s.scope == kSkillScopeProject &&
              s.projectId.trim() == project.id,
        )
        .toList();

    final addedChips = <String>[
      for (final u in project.upstreams) u.displayTitle,
      for (final s in projSkills) s.displayName,
    ];

    void openDetail() {
      unawaited(
        showWorkspaceProjectDetailDrawer(
          context,
          project: project,
          state: mcpState,
          machine: targetMachine?.toMcpOverviewFallback(),
        ),
      );
    }

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceHover.withValues(alpha: c.isDark ? 0.35 : 0.55),
        onTap: openDetail,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          child: Row(
            children: [
              Expanded(
                flex: 4,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      project.name.trim().isNotEmpty
                          ? project.name
                          : project.id,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      pathLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: qingyaMonoStyle(
                        size: 11.5,
                        color: c.textTertiary,
                        tabular: false,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                flex: 2,
                child: Text(
                  deviceScopeLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: mappedEntries.isEmpty
                        ? c.textTertiary
                        : c.textSecondary,
                  ),
                ),
              ),
              Expanded(
                flex: 3,
                child: addedChips.isEmpty
                    ? Text(
                        '—',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      )
                    : Wrap(
                        spacing: 6,
                        runSpacing: 5,
                        children: [
                          for (final label in addedChips.take(3))
                            _RuleChip(
                              label: '+ $label',
                              color: c.done,
                              background: c.doneSoft,
                            ),
                          if (addedChips.length > 3)
                            _RuleChip(
                              label: '+${addedChips.length - 3}',
                              color: c.textSecondary,
                              background: c.surfaceSubtle,
                            ),
                        ],
                      ),
              ),
              Expanded(
                flex: 2,
                child: project.disabledTools.isEmpty
                    ? Text(
                        '—',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      )
                    : Wrap(
                        spacing: 6,
                        runSpacing: 5,
                        children: [
                          for (final t in project.disabledTools.take(2))
                            _RuleChip(
                              label: '- $t',
                              color: c.confirm,
                              background: c.confirmSoft,
                            ),
                          if (project.disabledTools.length > 2)
                            _RuleChip(
                              label: '+${project.disabledTools.length - 2}',
                              color: c.textSecondary,
                              background: c.surfaceSubtle,
                            ),
                        ],
                      ),
              ),
              SizedBox(
                width: 72,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: QingyaInlineGhostPill(
                    label: '配置',
                    onTap: openDetail,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RuleChip extends StatelessWidget {
  const _RuleChip({
    required this.label,
    required this.color,
    required this.background,
  });

  final String label;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(QingyaRadius.xs + 1),
        border: Border.all(color: color.withValues(alpha: 0.24)),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: qingyaMonoStyle(
          size: 11,
          weight: FontWeight.w500,
          color: color,
          tabular: false,
        ),
      ),
    );
  }
}
