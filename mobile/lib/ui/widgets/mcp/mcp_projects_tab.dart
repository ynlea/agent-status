import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../common/local_path_picker.dart';
import '../common/qingya_form_widgets.dart';
import '../common/remote_dir_picker.dart';
import '../common/smooth_scroll.dart';
import '../empty_state.dart';
import '../skills/skill_detail_drawer.dart';
import '../skills/skill_import_wizard.dart';
import '../workspace/workspace_master_detail.dart';
import '../workspace/workspace_navigation.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';
import 'mcp_service_detail_sheet.dart';

/// 打开工作区项目详情右侧抽屉（基础信息 / 关联 MCP / 关联 SKILL）。
Future<void> showWorkspaceProjectDetailDrawer(
  BuildContext context, {
  required MCPProject project,
  required McpGatewayState state,
  MCPMachineOverviewItem? machine,
}) {
  final title = project.name.trim().isNotEmpty ? project.name : project.id;
  return showMcpDetailPanel<void>(
    context,
    title: title,
    drawerWidth: 660,
    child: _ProjectDetailDrawer(
      projectId: project.id,
      initialProject: project,
      fallbackState: state,
      initialMachine: machine,
    ),
  );
}

/// 打开新建/编辑项目弹窗，并在一次保存中同时写入项目定义与当前设备本地目录映射。
Future<bool> openAndSaveWorkspaceProjectEditor(
  BuildContext context,
  WidgetRef ref, {
  MCPProject? initial,
  String machineId = '',
  String machineName = '',
}) async {
  final conn = ref.read(activeConnectionProvider);
  final mcpState = ref.read(mcpGatewayRepositoryProvider);
  final mid = machineId.trim();
  final currentOverride = mid.isNotEmpty
      ? (resolveMachineOverride(mcpState, mid) ??
          MCPDeviceOverride(machineId: mid))
      : null;
  final currentPath = (initial != null && currentOverride != null)
      ? (currentOverride.projectRoots[initial.id] ?? '')
      : '';
  final canPick = canBrowseLocalMachinePaths(
    connection: conn,
    machineId: mid,
  );
  final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
  final machineOnline = mid.isNotEmpty &&
      (mcpState.machines.where((m) => m.machineId == mid).firstOrNull?.online ??
          true);
  Future<String?> Function(String initialPath)? onBrowse;
  if (canPick) {
    onBrowse = (_) => pickLocalDirectory(dialogTitle: '选择项目所在目录');
  } else if (mid.isNotEmpty && machineOnline) {
    onBrowse = (initialPath) => showRemoteDirectoryPickerSheet(
          context,
          machineName: machineName.trim().isNotEmpty ? machineName.trim() : mid,
          initialPath: initialPath,
          title: '选择项目目录',
          loadDirectories: ({String path = '', bool showHidden = false}) =>
              repo.listMachineDirectories(
            machineId: mid,
            path: path,
            showHidden: showHidden,
          ),
        );
  }

  final res = await showMcpProjectEditorSheet(
    context,
    initial: initial,
    machineId: mid,
    machineName: machineName,
    initialLocalPath: currentPath,
    canPickLocalDir: canPick,
    onBrowseDirectory: onBrowse,
  );
  if (res == null) return false;

  await repo.upsertProject(res.project);

  if (mid.isNotEmpty && res.localPath != null) {
    final latestState = ref.read(mcpGatewayRepositoryProvider);
    final ov = resolveMachineOverride(latestState, mid) ??
        MCPDeviceOverride(machineId: mid);
    final nextPath = res.localPath!.trim();
    final prevPath = (ov.projectRoots[res.project.id] ?? '').trim();
    if (nextPath != prevPath) {
      final nextRoots = Map<String, String>.from(ov.projectRoots);
      if (nextPath.isEmpty) {
        nextRoots.remove(res.project.id);
      } else {
        nextRoots[res.project.id] = nextPath;
      }
      await repo.upsertDeviceOverride(ov.copyWith(projectRoots: nextRoots));
    }
  }
  return true;
}

/// 工作区项目视图：
/// - 桌面宽屏采用主从双栏（Master-Detail）：左侧精简项目列表，右侧常驻详情区管理目录映射、专属服务与项目级技能
/// - 窄屏与移动端保持卡片列表与右侧详情抽屉
class McpProjectsTab extends ConsumerStatefulWidget {
  const McpProjectsTab({
    super.key,
    required this.state,
    this.machine,
    this.onCreateProject,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;
  final VoidCallback? onCreateProject;

  @override
  ConsumerState<McpProjectsTab> createState() => _McpProjectsTabState();
}

enum _ProjectQuickFilter { all, mapped }

class _McpProjectsTabState extends ConsumerState<McpProjectsTab> {
  String _lastHydrateMachineId = '';
  _ProjectQuickFilter _filter = _ProjectQuickFilter.all;
  String? _selectedProjectId;
  int _detailTab = 0;

  MCPMachineOverviewItem? _activeMachine() {
    if (widget.machine != null) return widget.machine;
    final all = collectKnownMcpMachines(
      widget.state,
      allowedMachineIds:
          ref.read(statusRepositoryProvider).authoritativeMachineIds,
    );
    return all.where((m) => m.online).firstOrNull ?? all.firstOrNull;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureDeviceDetailLoaded();
    });
  }

  @override
  void didUpdateWidget(covariant McpProjectsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureDeviceDetailLoaded();
    });
  }

  void _ensureDeviceDetailLoaded() {
    final target = _activeMachine();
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

  Future<void> _createProject(MCPMachineOverviewItem? targetMachine) async {
    if (widget.onCreateProject != null) {
      widget.onCreateProject!();
      return;
    }
    await openAndSaveWorkspaceProjectEditor(
      context,
      ref,
      machineId: targetMachine?.machineId ?? '',
      machineName: targetMachine?.machineName ?? '',
    );
  }

  Future<void> _openProjectDetail(
    MCPProject project,
    MCPMachineOverviewItem? targetMachine,
  ) {
    final title = project.name.trim().isNotEmpty ? project.name : project.id;
    return showMcpDetailPanel<void>(
      context,
      title: title,
      drawerWidth: 660,
      child: _ProjectDetailDrawer(
        projectId: project.id,
        initialProject: project,
        fallbackState: widget.state,
        initialMachine: targetMachine,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final wide = isWideLayout(context);
    final desktopEdit = isMcpDesktopEditMode(context);
    final skillState = ref.watch(skillRepositoryProvider);
    final projects = widget.state.config?.projects ?? const <MCPProject>[];
    final targetMachine = _activeMachine();
    final selectedMid = targetMachine?.machineId ?? '';
    final busy = widget.state.busyHint != null || skillState.busyHint != null;

    final override = selectedMid.isNotEmpty
        ? resolveMachineOverride(widget.state, selectedMid)
        : null;
    final projectRoots = override?.projectRoots ?? const <String, String>{};
    final mappedCount = projects
        .where((p) => (projectRoots[p.id] ?? '').trim().isNotEmpty)
        .length;
    final totalServices = projects.fold<int>(
      0,
      (sum, p) => sum + p.upstreams.length,
    );
    final totalSkills = projects.fold<int>(
      0,
      (sum, p) => sum + skillState.skillsForProject(p.id).length,
    );
    final showMappedFilter = selectedMid.isNotEmpty &&
        projects.length >= 2 &&
        mappedCount > 0 &&
        mappedCount < projects.length;
    final effectiveFilter =
        showMappedFilter ? _filter : _ProjectQuickFilter.all;
    final visibleProjects = effectiveFilter == _ProjectQuickFilter.mapped
        ? projects
            .where((p) => (projectRoots[p.id] ?? '').trim().isNotEmpty)
            .toList()
        : projects;

    return LayoutBuilder(
      builder: (context, constraints) {
        final c = context.qingya;
        final useMasterDetail =
            wide && constraints.maxWidth >= kQingyaMasterDetailMinWidth;

        final headerBlock = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!desktopEdit) ...[
              const McpDesktopOnlyHintCard(
                compact: true,
                title: '项目配置请在桌面端操作',
                subtitle: '手机端可浏览项目列表及绑定的服务与技能；新建项目、映射目录与配置服务请在桌面端操作。',
              ),
              const SizedBox(height: 12),
            ],
            _ProjectsPulseBar(
              totalProjects: projects.length,
              mappedCount: mappedCount,
              hasActiveMachine: selectedMid.isNotEmpty,
              totalServices: totalServices,
              totalSkills: totalSkills,
              showFilter: showMappedFilter,
              filter: effectiveFilter,
              onFilterChanged: (next) => setState(() => _filter = next),
              trailingAction: (!wide && desktopEdit)
                  ? McpSoftActionButton(
                      label: '新建项目',
                      icon: Icons.add_rounded,
                      primary: true,
                      compact: true,
                      onTap: busy
                          ? null
                          : () => unawaited(_createProject(targetMachine)),
                    )
                  : null,
            ),
            const SizedBox(height: 12),
          ],
        );

        Widget buildEmptyProjects() => DashboardCard(
              child: EmptyState(
                compact: true,
                icon: Icons.folder_open_rounded,
                title: '暂无工作区项目',
                subtitle: '选择或填写本机项目目录即可创建项目，统一管理该仓库的专属工具服务与项目级技能。',
                action: desktopEdit
                    ? McpSoftActionButton(
                        label: '新建项目',
                        icon: Icons.add_rounded,
                        primary: true,
                        compact: true,
                        onTap: busy
                            ? null
                            : () => unawaited(_createProject(targetMachine)),
                      )
                    : null,
              ),
            );

        Widget buildFilteredEmpty() => DashboardCard(
              child: EmptyState(
                compact: true,
                icon: Icons.filter_list_off_rounded,
                title: '当前设备上没有已映射目录的项目',
                subtitle: '切换查看全部项目，选中项目后可在右侧为当前设备配置本地代码目录。',
                action: McpSoftActionButton(
                  label: '查看全部',
                  icon: Icons.grid_view_rounded,
                  compact: true,
                  onTap: () => setState(() => _filter = _ProjectQuickFilter.all),
                ),
              ),
            );

        if (useMasterDetail) {
          final hasVisible = projects.isNotEmpty && visibleProjects.isNotEmpty;
          final activeProject = hasVisible
              ? (visibleProjects
                      .where((p) => p.id == _selectedProjectId)
                      .firstOrNull ??
                  visibleProjects.first)
              : null;

          Widget buildProjectRailItem(MCPProject project, bool isSelected) {
            final title =
                project.name.trim().isNotEmpty ? project.name : project.id;
            final accent = parseMcpHexColor(project.color) ?? c.done;
            final mappedPath = (projectRoots[project.id] ?? '').trim();
            final hasPath = mappedPath.isNotEmpty;
            final skillCount = skillState.skillsForProject(project.id).length;

            final subtitle = [
              '${project.upstreams.length} 服务 · $skillCount 技能',
              if (selectedMid.isNotEmpty && !hasPath) '未映射',
            ].join(' · ');

            return WorkspaceMasterRailTile(
              key: ValueKey('project-rail-${project.id}'),
              selected: isSelected,
              accentColor: accent,
              onTap: () {
                if (isSelected) return;
                setState(() => _selectedProjectId = project.id);
              },
              leading: Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: c.isDark ? 0.16 : 0.11),
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  border: Border.all(
                    color: accent.withValues(alpha: c.isDark ? 0.28 : 0.20),
                    width: 0.7,
                  ),
                ),
                child: Icon(Icons.folder_rounded, size: 16, color: accent),
              ),
              title: title,
              subtitle: subtitle,
              trailing: selectedMid.isNotEmpty
                  ? WorkspaceRailStatusDot(
                      color: hasPath ? accent : c.border,
                      filled: hasPath,
                      tooltip: hasPath ? '已映射：$mappedPath' : '未映射当前设备目录',
                    )
                  : null,
            );
          }

          final Widget mainContent;
          if (projects.isEmpty) {
            mainContent = buildEmptyProjects();
          } else if (activeProject == null) {
            mainContent = buildFilteredEmpty();
          } else {
            mainContent = WorkspaceMasterDetailShell(
              railTitle: '工作区项目 (${visibleProjects.length})',
              railLegend: selectedMid.isNotEmpty
                  ? Tooltip(
                      message: '实心点：当前设备已映射目录 · 空心圈：尚未映射',
                      child: Text(
                        '目录映射',
                        style: TextStyle(fontSize: 10.5, color: c.textTertiary),
                      ),
                    )
                  : null,
              itemCount: visibleProjects.length,
              itemBuilder: (context, i) => buildProjectRailItem(
                visibleProjects[i],
                visibleProjects[i].id == activeProject.id,
              ),
              railFooter: (desktopEdit &&
                      !busy &&
                      effectiveFilter == _ProjectQuickFilter.all)
                  ? WorkspaceRailFooterButton(
                      label: '新建更多项目',
                      onTap: () => unawaited(_createProject(targetMachine)),
                    )
                  : null,
              detailKey: ValueKey(
                'project-inline-$selectedMid-${activeProject.id}',
              ),
              detail: _ProjectDetailDrawer(
                key: ValueKey(
                  'project-detail-pane-$selectedMid-${activeProject.id}',
                ),
                embedded: true,
                initialTab: _detailTab,
                onTabChanged: (t) => _detailTab = t,
                onDeleted: () {
                  if (!mounted) return;
                  setState(() => _selectedProjectId = null);
                },
                projectId: activeProject.id,
                initialProject: activeProject,
                fallbackState: widget.state,
                initialMachine: targetMachine,
              ),
            );
          }

          if (constraints.hasBoundedHeight) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                headerBlock,
                Expanded(
                  child: hasVisible
                      ? mainContent
                      : SingleChildScrollView(
                          physics: qingyaScrollPhysics(),
                          child: mainContent,
                        ),
                ),
              ],
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              headerBlock,
              if (hasVisible)
                SizedBox(height: 600, child: mainContent)
              else
                mainContent,
            ],
          );
        }

        // 窄屏与移动端：紧凑卡片流 + 点击打开项目详情抽屉
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            headerBlock,
            if (projects.isEmpty)
              buildEmptyProjects()
            else if (visibleProjects.isEmpty)
              buildFilteredEmpty()
            else
              _ProjectSummaryCardGrid(
                projects: visibleProjects,
                projectRoots: projectRoots,
                hasActiveMachine: selectedMid.isNotEmpty,
                skillState: skillState,
                onOpenProject: (p) =>
                    unawaited(_openProjectDetail(p, targetMachine)),
              ),
          ],
        );
      },
    );
  }
}

class _ProjectsPulseBar extends StatelessWidget {
  const _ProjectsPulseBar({
    required this.totalProjects,
    required this.mappedCount,
    required this.hasActiveMachine,
    required this.totalServices,
    required this.totalSkills,
    required this.showFilter,
    required this.filter,
    required this.onFilterChanged,
    this.trailingAction,
  });

  final int totalProjects;
  final int mappedCount;
  final bool hasActiveMachine;
  final int totalServices;
  final int totalSkills;
  final bool showFilter;
  final _ProjectQuickFilter filter;
  final ValueChanged<_ProjectQuickFilter> onFilterChanged;
  final Widget? trailingAction;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

    Widget statSpan(String value, String label, {Color? valueColor}) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: valueColor ?? c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(width: 3),
          Text(
            label,
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ],
      );
    }

    Widget dotSep() => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Text('·', style: TextStyle(color: c.textTertiary)),
        );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 6,
              children: [
                QingyaBreathingDot(
                  color: totalProjects > 0 ? c.done : c.textTertiary,
                  size: 7,
                  breathing: false,
                ),
                const SizedBox(width: 8),
                if (totalProjects == 0)
                  Text(
                    '按代码仓库隔离管理专属工具服务与项目级技能',
                    style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                  )
                else ...[
                  statSpan('$totalProjects', '个项目'),
                  if (hasActiveMachine) ...[
                    dotSep(),
                    statSpan(
                      '$mappedCount/$totalProjects',
                      '已映射目录',
                      valueColor: mappedCount > 0 ? c.done : c.textTertiary,
                    ),
                  ],
                  dotSep(),
                  statSpan('$totalServices', '专属服务'),
                  dotSep(),
                  statSpan('$totalSkills', '项目技能'),
                ],
              ],
            ),
          ),
          if (showFilter) ...[
            const SizedBox(width: 12),
            SegmentedToggle<_ProjectQuickFilter>(
              compact: true,
              value: filter,
              options: const [
                (_ProjectQuickFilter.all, '全部'),
                (_ProjectQuickFilter.mapped, '已映射'),
              ],
              onChanged: onFilterChanged,
            ),
          ],
          if (trailingAction != null) ...[
            const SizedBox(width: 8),
            trailingAction!,
          ],
        ],
      ),
    );
  }
}

class _ProjectSummaryCardGrid extends StatelessWidget {
  const _ProjectSummaryCardGrid({
    required this.projects,
    required this.projectRoots,
    required this.hasActiveMachine,
    required this.skillState,
    required this.onOpenProject,
  });

  final List<MCPProject> projects;
  final Map<String, String> projectRoots;
  final bool hasActiveMachine;
  final SkillState skillState;
  final ValueChanged<MCPProject> onOpenProject;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        final cols = maxW >= 600 ? 2 : 1;
        final rowCount = (projects.length + cols - 1) ~/ cols;

        Widget buildCard(MCPProject project, int index) {
          final mappedPath = (projectRoots[project.id] ?? '').trim();
          final skillCount = skillState.skillsForProject(project.id).length;
          return QingyaEntrance(
            key: ValueKey('project-card-${project.id}'),
            index: index,
            child: _ProjectSummaryCard(
              project: project,
              mappedPath: mappedPath,
              hasActiveMachine: hasActiveMachine,
              skillCount: skillCount,
              onTap: () => onOpenProject(project),
            ),
          );
        }

        if (cols == 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < projects.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                RepaintBoundary(child: buildCard(projects[i], i)),
              ],
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var r = 0; r < rowCount; r++) ...[
              if (r > 0) const SizedBox(height: 12),
              RepaintBoundary(
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var col = 0; col < cols; col++) ...[
                        if (col > 0) const SizedBox(width: 12),
                        Expanded(
                          child: () {
                            final idx = r * cols + col;
                            if (idx < projects.length) {
                              return buildCard(projects[idx], idx);
                            }
                            return const SizedBox.shrink();
                          }(),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// 严格等高的轻芽项目摘要卡片（与代理卡片 1:1 保持同一秩序与顶部细色线）。
class _ProjectSummaryCard extends StatelessWidget {
  const _ProjectSummaryCard({
    required this.project,
    required this.mappedPath,
    required this.hasActiveMachine,
    required this.skillCount,
    required this.onTap,
  });

  final MCPProject project;
  final String mappedPath;
  final bool hasActiveMachine;
  final int skillCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final title = project.name.trim().isNotEmpty ? project.name : project.id;
    final accent = parseMcpHexColor(project.color) ?? c.done;
    final hasPath = mappedPath.isNotEmpty;

    return DashboardCard(
      padding: EdgeInsets.zero,
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: 2,
            child: ColoredBox(
              color: hasPath
                  ? accent.withValues(alpha: 0.84)
                  : accent.withValues(alpha: 0.36),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: c.isDark ? 0.16 : 0.10),
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        border: Border.all(
                          color:
                              accent.withValues(alpha: c.isDark ? 0.28 : 0.20),
                          width: 0.7,
                        ),
                      ),
                      child: Icon(Icons.folder_rounded, size: 17, color: accent),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 17,
                      color: c.textTertiary,
                    ),
                  ],
                ),
                const SizedBox(height: 11),
                Container(
                  height: 33,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  alignment: Alignment.centerLeft,
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle.withValues(
                      alpha: c.isDark ? 0.45 : 0.68,
                    ),
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    border: Border.all(color: c.hairline, width: 0.65),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        hasPath
                            ? Icons.folder_open_rounded
                            : Icons.link_off_rounded,
                        size: 13.5,
                        color: hasPath ? c.textSecondary : c.textTertiary,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          hasPath
                              ? mappedPath
                              : (hasActiveMachine ? '未映射当前设备目录' : '暂无在线设备映射'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: hasPath
                              ? qingyaMonoStyle(
                                  size: 11.5,
                                  color: c.textSecondary,
                                  tabular: false,
                                )
                              : TextStyle(
                                  fontSize: 12,
                                  color: c.textTertiary,
                                ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 11),
                const QingyaDashedDivider(),
                const SizedBox(height: 9),
                Row(
                  children: [
                    Text(
                      '${project.upstreams.length} 专属服务 · $skillCount 项目技能',
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textSecondary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    const Spacer(),
                    if (project.disabledTools.isNotEmpty)
                      Text(
                        '禁用 ${project.disabledTools.length} 工具',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 项目详情配置工作区（同时支持桌面端常驻内嵌与移动端侧滑抽屉）：三页签（基础信息 | MCP管理 | SKILL管理）集中管理目录映射、项目专属工具服务与项目级技能。
class _ProjectDetailDrawer extends ConsumerStatefulWidget {
  const _ProjectDetailDrawer({
    super.key,
    required this.projectId,
    required this.initialProject,
    required this.fallbackState,
    this.initialMachine,
    this.embedded = false,
    this.initialTab = 0,
    this.onTabChanged,
    this.onDeleted,
  });

  final String projectId;
  final MCPProject initialProject;
  final McpGatewayState fallbackState;
  final MCPMachineOverviewItem? initialMachine;
  final bool embedded;
  final int initialTab;
  final ValueChanged<int>? onTabChanged;
  final VoidCallback? onDeleted;

  @override
  ConsumerState<_ProjectDetailDrawer> createState() =>
      _ProjectDetailDrawerState();
}

class _ProjectDetailDrawerState extends ConsumerState<_ProjectDetailDrawer> {
  late int _tab;
  bool _reverseTab = false;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab.clamp(0, 2);
  }

  void _switchTab(int next) {
    if (next == _tab) return;
    setState(() {
      _reverseTab = next < _tab;
      _tab = next;
    });
    widget.onTabChanged?.call(next);
  }

  void _closeDrawer() {
    if (widget.embedded) {
      widget.onDeleted?.call();
      return;
    }
    final stack = QingyaDrawerStack.maybeOf(context);
    if (stack != null) {
      stack.closeAll();
    } else {
      Navigator.of(context).pop();
    }
  }

  MCPMachineOverviewItem? _resolveMachine(McpGatewayState state) {
    final all = collectKnownMcpMachines(
      state,
      allowedMachineIds:
          ref.read(statusRepositoryProvider).authoritativeMachineIds,
    );
    if (widget.initialMachine != null) {
      return all
              .where((m) => m.machineId == widget.initialMachine!.machineId)
              .firstOrNull ??
          widget.initialMachine;
    }
    return all.where((m) => m.online).firstOrNull ?? all.firstOrNull;
  }

  Future<void> _editLocalRoot(
    McpGatewayRepository repo, {
    required MCPMachineOverviewItem machine,
    required MCPDeviceOverride override,
    required MCPProject project,
    required String currentPath,
    required bool canPickLocalDir,
  }) async {
    Future<String?> Function(String initialPath)? onBrowse;
    if (canPickLocalDir) {
      onBrowse = (_) => pickLocalDirectory(dialogTitle: '选择项目所在目录');
    } else if (machine.online) {
      onBrowse = (initialPath) => showRemoteDirectoryPickerSheet(
            context,
            machineName: machine.machineName,
            initialPath: initialPath,
            title: '选择项目目录',
            loadDirectories: ({String path = '', bool showHidden = false}) =>
                repo.listMachineDirectories(
              machineId: machine.machineId,
              path: path,
              showHidden: showHidden,
            ),
          );
    }
    final saved = await showQingyaAdaptiveSheet<String>(
      context: context,
      desktopMaxWidth: 480,
      builder: (_) => _ProjectLocalRootEditorSheet(
        projectTitle: project.name.isEmpty ? project.id : project.name,
        machineName: machine.machineName,
        initialPath: currentPath,
        canPickLocalDir: canPickLocalDir,
        onBrowseDirectory: onBrowse,
      ),
    );
    if (saved == null) return;
    final nextRoots = Map<String, String>.from(override.projectRoots);
    if (saved.isEmpty) {
      nextRoots.remove(project.id);
    } else {
      nextRoots[project.id] = saved;
    }
    await repo.upsertDeviceOverride(override.copyWith(projectRoots: nextRoots));
  }

  Future<void> _quickBrowseAndSaveRoot(
    McpGatewayRepository repo, {
    required MCPMachineOverviewItem machine,
    required MCPDeviceOverride override,
    required MCPProject project,
    required bool canPickLocalDir,
    required String currentPath,
  }) async {
    final picked = canPickLocalDir
        ? await pickLocalDirectory(dialogTitle: '选择项目所在目录')
        : await showRemoteDirectoryPickerSheet(
            context,
            machineName: machine.machineName,
            initialPath: currentPath,
            title: '选择项目目录',
            loadDirectories: ({String path = '', bool showHidden = false}) =>
                repo.listMachineDirectories(
              machineId: machine.machineId,
              path: path,
              showHidden: showHidden,
            ),
          );
    if (!mounted || picked == null || picked.isEmpty) return;
    final nextRoots = Map<String, String>.from(override.projectRoots)
      ..[project.id] = picked;
    await repo.upsertDeviceOverride(override.copyWith(projectRoots: nextRoots));
  }

  Future<void> _addService(
    McpGatewayRepository repo, {
    required MCPProject project,
    required List<MCPUpstreamTemplate> globalServices,
    required List<MCPUpstreamTemplate> localServices,
    required String machineName,
  }) async {
    final picked = await showQingyaAdaptiveSheet<_AddServiceResult>(
      context: context,
      desktopMaxWidth: 560,
      mobileHeightFactor: 0.92,
      builder: (ctx) => _AddProjectServiceSheet(
        project: project,
        globalServices: globalServices,
        localServices: localServices,
        existingIds: {for (final u in project.upstreams) u.id},
        machineName: machineName,
      ),
    );
    if (picked == null || !mounted) return;

    if (picked.blank) {
      final name = project.name.trim().isNotEmpty ? project.name : project.id;
      final tpl = await showMcpUpstreamEditorSheet(
        context,
        scope: project.id,
        sheetTitle: '添加专属服务 · $name',
      );
      if (tpl != null) {
        await repo.upsertProjectUpstream(project.id, tpl);
      }
      return;
    }

    await repo.addProjectUpstreams(project, picked.templates);
  }

  Future<void> _addProjectSkills(
    SkillRepository skillRepo, {
    required MCPProject project,
    required SkillState skillState,
    required List<String> managedAgents,
    required String machineId,
  }) async {
    final existingIds = {
      for (final s in skillState.skillsForProject(project.id)) s.id,
    };
    final picked = await showQingyaAdaptiveSheet<_AddProjectSkillResult>(
      context: context,
      desktopMaxWidth: 560,
      mobileHeightFactor: 0.88,
      expandMobileHeight: true,
      builder: (sheetCtx) => _AddProjectSkillSheet(
        project: project,
        allSkills: skillState.skills,
        existingSkillIds: existingIds,
        managedAgents: managedAgents,
        onJumpToAgents: () {
          Navigator.of(sheetCtx).pop();
          _closeDrawer();
          navigateToAgents(context, ref, machineId: machineId);
        },
      ),
    );
    if (picked == null || picked.skillIds.isEmpty || picked.clientIds.isEmpty) {
      return;
    }
    final items = <SkillAssignment>[
      for (final sid in picked.skillIds)
        for (final cid in picked.clientIds)
          SkillAssignment(
            skillId: sid,
            machineId: '',
            clientId: cid,
            scope: kSkillScopeProject,
            projectId: project.id,
            enabled: true,
          ),
    ];
    await skillRepo.batchUpsertAssignments(items);
  }

  Future<void> _toggleProjectSkill(
    SkillRepository skillRepo, {
    required SkillState skillState,
    required MCPProject project,
    required SkillRecord skill,
    required bool enabled,
    required List<String> managedAgents,
  }) async {
    final pid = project.id.trim();
    final existingClients = <String>{
      for (final a in skillState.assignments)
        if (a.skillId == skill.id &&
            normalizeSkillAssignmentScope(a.scope) == kSkillScopeProject &&
            a.projectId.trim() == pid)
          a.clientId.trim().toLowerCase(),
    };
    final managedSet =
        managedAgents.map((e) => e.trim().toLowerCase()).toSet();
    final targetClients = <String>{
      if (managedSet.isNotEmpty)
        ...existingClients.where(managedSet.contains)
      else
        ...existingClients,
    };
    if (enabled && targetClients.isEmpty) {
      targetClients.addAll(managedSet);
    }

    if (targetClients.isEmpty) {
      if (skill.scope == kSkillScopeProject && skill.projectId.trim() == pid) {
        await skillRepo.toggleSkillEnabled(skill, enabled);
      } else if (mounted) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(content: Text('请先在「代理」页开启至少一个代理的技能同步')),
          );
      }
      return;
    }

    if (enabled && !skill.enabled) {
      unawaited(skillRepo.toggleSkillEnabled(skill, true));
    }
    unawaited(
      skillRepo.batchUpsertAssignments([
        for (final cid in targetClients)
          SkillAssignment(
            skillId: skill.id,
            machineId: '',
            clientId: cid,
            scope: kSkillScopeProject,
            projectId: pid,
            enabled: enabled,
          ),
      ]),
    );
  }

  Future<void> _removeProjectSkill(
    SkillRepository skillRepo, {
    required SkillState skillState,
    required MCPProject project,
    required SkillRecord skill,
  }) async {
    final title = project.name.trim().isNotEmpty ? project.name : project.id;
    final confirmed = await showMcpConfirmDialog(
      context,
      title: '从项目移除技能',
      message:
          '确定从项目「$title」移除技能「${skill.displayName}」吗？仅停止向该项目目录同步，不会删除技能库中的技能本体。',
      confirmLabel: '确认移除',
      danger: false,
    );
    if (!confirmed || !mounted) return;

    final pid = project.id.trim();
    final existingAssigns = [
      for (final a in skillState.assignments)
        if (a.skillId == skill.id &&
            normalizeSkillAssignmentScope(a.scope) == kSkillScopeProject &&
            a.projectId.trim() == pid &&
            a.enabled)
          SkillAssignment(
            id: a.id,
            skillId: a.skillId,
            machineId: a.machineId,
            clientId: a.clientId,
            targetKey: a.targetKey,
            scope: kSkillScopeProject,
            projectId: pid,
            enabled: false,
            deployMode: a.deployMode,
          ),
    ];
    if (existingAssigns.isNotEmpty) {
      await skillRepo.batchUpsertAssignments(existingAssigns);
    }
    if (skill.scope == kSkillScopeProject && skill.projectId.trim() == pid) {
      await skillRepo.updateSkillRecord(
        skill.copyWith(scope: kSkillScopeGlobal, projectId: ''),
      );
    }
  }

  Future<void> _confirmDeleteProject(
    McpGatewayRepository repo,
    MCPProject project,
  ) async {
    final title = project.name.trim().isNotEmpty ? project.name : project.id;
    final ok = await showMcpConfirmDialog(
      context,
      title: '删除项目',
      message:
          '确定删除项目「$title」及其 ${project.upstreams.length} 个专属服务配置吗？本地代码仓库文件不会受影响。',
      confirmLabel: '确认删除',
      danger: true,
    );
    if (!ok || !mounted) return;
    await repo.deleteProject(project.id);
    if (mounted) _closeDrawer();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final drawerStack = QingyaDrawerStack.maybeOf(context);
    final showTopHeader =
        !widget.embedded && (drawerStack == null || drawerStack.depth <= 1);
    final desktopEdit = isMcpDesktopEditMode(context);
    final conn = ref.watch(activeConnectionProvider);
    final liveMcpState = ref.watch(mcpGatewayRepositoryProvider);
    final mcpState =
        liveMcpState.config != null ? liveMcpState : widget.fallbackState;
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final skillState = ref.watch(skillRepositoryProvider);
    final skillRepo = ref.read(skillRepositoryProvider.notifier);

    final project = (mcpState.config?.projects ?? const <MCPProject>[])
            .where((p) => p.id == widget.projectId)
            .firstOrNull ??
        widget.initialProject;
    final title = project.name.trim().isNotEmpty ? project.name : project.id;
    final accent = parseMcpHexColor(project.color) ?? c.done;
    final busy = mcpState.busyHint != null || skillState.busyHint != null;

    final targetMachine = _resolveMachine(mcpState);
    final selectedMid = targetMachine?.machineId ?? '';
    final canPickLocal = canBrowseLocalMachinePaths(
      connection: conn,
      machineId: selectedMid,
    );
    final override = selectedMid.isNotEmpty
        ? (resolveMachineOverride(mcpState, selectedMid) ??
            MCPDeviceOverride(machineId: selectedMid))
        : null;
    final mappedPath = (override?.projectRoots[project.id] ?? '').trim();

    final managedAgents = selectedMid.isNotEmpty
        ? skillState.settings.managedClientsFor(selectedMid)
        : const <String>[];
    final skillMachine =
        selectedMid.isNotEmpty ? skillState.statusFor(selectedMid) : null;
    final projectSkills = skillState.skillsForProject(project.id);
    final projectSkillDirs = _dedupProjectSkillDirs(
      skillMachine?.clients ?? const <SkillClientStatus>[],
      project.id,
      managedAgents: managedAgents,
    );
    final allLocalServices = <MCPUpstreamTemplate>[
      if (override != null) ...override.localUpstreams,
    ];

    final projectHeroHeader = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Container(
              width: 42,
              height: 42,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: c.isDark ? 0.18 : 0.12),
                borderRadius: BorderRadius.circular(QingyaRadius.md),
              ),
              child: Icon(Icons.folder_rounded, size: 21, color: accent),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      '标识 ${project.id}',
                      if (project.disabledTools.isNotEmpty)
                        '禁用 ${project.disabledTools.length} 项工具',
                    ].join(' · '),
                    style: TextStyle(
                      fontSize: 12,
                      color: c.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
            if (desktopEdit)
              McpSoftActionButton(
                label: '编辑项目',
                icon: Icons.edit_outlined,
                compact: true,
                onTap: busy
                    ? null
                    : () => unawaited(
                          openAndSaveWorkspaceProjectEditor(
                            context,
                            ref,
                            initial: project,
                            machineId: selectedMid,
                            machineName: targetMachine?.machineName ?? '',
                          ),
                        ),
              ),
          ],
        ),
        if (project.description.isNotEmpty || project.note.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(
            [
              if (project.description.isNotEmpty) project.description,
              if (project.note.isNotEmpty) project.note,
            ].join(' · '),
            style: TextStyle(
              fontSize: 12,
              color: c.textSecondary,
              height: 1.4,
            ),
          ),
        ],
      ],
    );

    Widget buildBasicInfoTab() => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 1. 当前设备项目目录映射
            if (targetMachine != null && override != null) ...[
              Row(
                children: [
                  Text(
                    '项目目录（${targetMachine.machineName}）',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: c.textSecondary,
                    ),
                  ),
                  const Spacer(),
                  if (desktopEdit) ...[
                    if (canPickLocal || targetMachine.online) ...[
                      QingyaInlineGhostPill(
                        label: '浏览选择…',
                        icon: Icons.folder_open_rounded,
                        onTap: busy
                            ? null
                            : () => unawaited(
                                  _quickBrowseAndSaveRoot(
                                    repo,
                                    machine: targetMachine,
                                    override: override,
                                    project: project,
                                    canPickLocalDir: canPickLocal,
                                    currentPath: mappedPath,
                                  ),
                                ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    QingyaInlineGhostPill(
                      label: mappedPath.isEmpty ? '填写目录' : '修改目录',
                      onTap: busy
                          ? null
                          : () => unawaited(
                                _editLocalRoot(
                                  repo,
                                  machine: targetMachine,
                                  override: override,
                                  project: project,
                                  currentPath: mappedPath,
                                  canPickLocalDir: canPickLocal,
                                ),
                              ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle.withValues(
                    alpha: c.isDark ? 0.45 : 0.68,
                  ),
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  border: Border.all(
                    color: c.hairline.withValues(alpha: 0.7),
                    width: 0.8,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      mappedPath.isNotEmpty
                          ? Icons.folder_open_rounded
                          : Icons.link_off_rounded,
                      size: 15,
                      color: mappedPath.isNotEmpty
                          ? c.textSecondary
                          : c.textTertiary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: mappedPath.isNotEmpty
                          ? SelectableText(
                              mappedPath,
                              style: qingyaMonoStyle(
                                size: 12,
                                color: c.textPrimary,
                                tabular: false,
                              ),
                            )
                          : Text(
                              '尚未映射当前设备上的代码目录',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                            ),
                    ),
                    if (mappedPath.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      QingyaInlineGhostPill(
                        label: '复制',
                        icon: Icons.copy_rounded,
                        onTap: () => copyMcpText(context, '项目目录', mappedPath),
                      ),
                    ],
                  ],
                ),
              ),
            ],

            // 2. 项目覆写概览（快捷查看专属服务、项目技能与同步目录）
            const SizedBox(height: 18),
            Text(
              '覆写配置概览',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            LayoutBuilder(
              builder: (context, constraints) {
                Widget buildSummaryTile({
                  required IconData icon,
                  required String label,
                  required String value,
                  required String hint,
                  required VoidCallback onTap,
                }) {
                  return Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: onTap,
                      borderRadius: BorderRadius.circular(QingyaRadius.sm + 2),
                      hoverColor: c.surfaceHover.withValues(
                        alpha: c.isDark ? 0.5 : 0.7,
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 13,
                          vertical: 11,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle.withValues(
                            alpha: c.isDark ? 0.42 : 0.62,
                          ),
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.sm + 2),
                          border: Border.all(
                            color: c.hairline.withValues(alpha: 0.72),
                            width: 0.8,
                          ),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 32,
                              height: 32,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: c.card,
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                                border: Border.all(
                                  color: c.hairline,
                                  width: 0.7,
                                ),
                              ),
                              child: Icon(
                                icon,
                                size: 16,
                                color: c.textSecondary,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        label,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        value,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w700,
                                          color: accent,
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    hint,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 16,
                              color: c.textTertiary,
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }

                final mcpTile = buildSummaryTile(
                  icon: Icons.hub_outlined,
                  label: '项目专属服务',
                  value: '${project.upstreams.length}',
                  hint: project.upstreams.isEmpty
                      ? '默认继承全局共享服务，点击前往配置'
                      : '已配置 ${project.upstreams.length} 项项目级 MCP 服务',
                  onTap: () => _switchTab(1),
                );
                final skillTile = buildSummaryTile(
                  icon: Icons.auto_awesome_outlined,
                  label: '项目级技能',
                  value: '${projectSkills.length}',
                  hint: projectSkills.isEmpty
                      ? '从技能库添加或扫描当前仓库目录'
                      : '已绑定 ${projectSkills.length} 项项目级 SKILL',
                  onTap: () => _switchTab(2),
                );

                if (constraints.maxWidth < 520) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      mcpTile,
                      const SizedBox(height: 8),
                      skillTile,
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: mcpTile),
                    const SizedBox(width: 10),
                    Expanded(child: skillTile),
                  ],
                );
              },
            ),

            if (projectSkillDirs.isNotEmpty) ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '已识别技能目录：',
                    style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                  ),
                  for (final d in projectSkillDirs.take(4))
                    Tooltip(
                      message: [
                        d.path,
                        '已同步 ${d.managedCount} · 本地未纳管 ${d.unmanagedCount}',
                        if (d.agents.isNotEmpty)
                          '关联代理：${d.agents.map(skillClientDisplayName).join('、')}',
                      ].join('\n'),
                      child: McpTagPill(
                        label: d.shortLabel,
                        color: c.textSecondary,
                        background: c.surfaceSubtle,
                        icon: Icons.folder_outlined,
                      ),
                    ),
                ],
              ),
            ],

            // 3. 底部删除操作
            if (desktopEdit) ...[
              const SizedBox(height: 24),
              Divider(height: 1, color: c.divider),
              const SizedBox(height: 16),
              Align(
                alignment: Alignment.centerRight,
                child: McpSoftActionButton(
                  label: '删除项目',
                  icon: Icons.delete_outline_rounded,
                  danger: true,
                  compact: true,
                  onTap: busy
                      ? null
                      : () => unawaited(
                            _confirmDeleteProject(repo, project),
                          ),
                ),
              ),
            ],
          ],
        );

    Widget buildMcpManageTab() => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  '项目专属服务（${project.upstreams.length}）',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const Spacer(),
                if (desktopEdit)
                  McpSoftActionButton(
                    label: '添加专属服务',
                    icon: Icons.add_rounded,
                    compact: true,
                    onTap: busy
                        ? null
                        : () => unawaited(
                              _addService(
                                repo,
                                project: project,
                                globalServices: mcpState.config?.upstreams ??
                                    const <MCPUpstreamTemplate>[],
                                localServices: allLocalServices,
                                machineName:
                                    targetMachine?.machineName ?? '设备专属',
                              ),
                            ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            if (project.upstreams.isEmpty)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 16,
                ),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle.withValues(
                    alpha: c.isDark ? 0.38 : 0.58,
                  ),
                  borderRadius: BorderRadius.circular(QingyaRadius.md),
                  border: Border.all(
                    color: c.hairline.withValues(alpha: 0.7),
                    width: 0.8,
                  ),
                ),
                child: Text(
                  '该项目暂无专属工具服务，编码代理在此目录下将使用全局共享服务。',
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary,
                  ),
                ),
              )
            else
              WorkspaceResponsiveTileGrid(
                itemCount: project.upstreams.length,
                singleColumnPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                itemBuilder: (_, i) => _ProjectUpstreamRow(
                  svc: project.upstreams[i],
                  desktopEdit: desktopEdit,
                  busy: busy,
                  onTap: targetMachine == null
                      ? null
                      : () => unawaited(
                            showMcpServiceDetailSheet(
                              context,
                              machineId: targetMachine.machineId,
                              machineName: targetMachine.machineName,
                              serviceId: mcpServiceId(
                                project.id,
                                project.upstreams[i].id,
                              ),
                              upstreamId: project.upstreams[i].id,
                              isLocalOnly: false,
                              machineOnline: targetMachine.online,
                            ),
                          ),
                  onEdit: () async {
                    final edited = await showMcpUpstreamEditorSheet(
                      context,
                      initial: project.upstreams[i],
                      scope: project.id,
                      sheetTitle:
                          '编辑项目服务 · ${project.upstreams[i].displayTitle}',
                    );
                    if (edited != null) {
                      await repo.upsertProjectUpstream(
                        project.id,
                        edited,
                      );
                    }
                  },
                  onToggle: (v) => unawaited(
                    repo.toggleProjectUpstream(
                      project.id,
                      project.upstreams[i],
                      v,
                    ),
                  ),
                  onDelete: () async {
                    final ok = await showMcpConfirmDialog(
                      context,
                      title: '移除项目服务',
                      message:
                          '确定从项目「$title」移除服务「${project.upstreams[i].displayTitle}」吗？',
                    );
                    if (ok) {
                      await repo.deleteProjectUpstream(
                        project.id,
                        project.upstreams[i].id,
                      );
                    }
                  },
                ),
              ),
          ],
        );

    Widget buildSkillManageTab() => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '项目级技能（${projectSkills.length}）',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.textSecondary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    if (projectSkillDirs.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      for (final d in projectSkillDirs.take(2)) ...[
                        Tooltip(
                          message: [
                            d.path,
                            '已同步 ${d.managedCount} · 本地未纳管 ${d.unmanagedCount}',
                            if (d.agents.isNotEmpty)
                              '关联代理：${d.agents.map(skillClientDisplayName).join('、')}',
                          ].join('\n'),
                          child: McpTagPill(
                            label: d.shortLabel,
                            color: c.textSecondary,
                            background: c.surfaceSubtle,
                            icon: Icons.folder_outlined,
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                    ],
                  ],
                ),
                if (desktopEdit)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (targetMachine != null &&
                          targetMachine.online &&
                          mappedPath.isNotEmpty) ...[
                        McpSoftActionButton(
                          label: '扫描项目目录',
                          icon: Icons.folder_copy_outlined,
                          compact: true,
                          onTap: busy
                              ? null
                              : () => unawaited(
                                    showSkillImportWizardDialog(
                                      context,
                                      machineId: targetMachine.machineId,
                                      machineName: targetMachine.machineName,
                                      projectId: project.id,
                                      projectName: title,
                                    ),
                                  ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      McpSoftActionButton(
                        label: '添加技能',
                        icon: Icons.add_rounded,
                        compact: true,
                        onTap: busy
                            ? null
                            : () => unawaited(
                                  _addProjectSkills(
                                    skillRepo,
                                    project: project,
                                    skillState: skillState,
                                    managedAgents: managedAgents,
                                    machineId: selectedMid,
                                  ),
                                ),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 10),
            if (projectSkills.isEmpty)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 16,
                ),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle.withValues(
                    alpha: c.isDark ? 0.38 : 0.58,
                  ),
                  borderRadius: BorderRadius.circular(QingyaRadius.md),
                  border: Border.all(
                    color: c.hairline.withValues(alpha: 0.7),
                    width: 0.8,
                  ),
                ),
                child: Text(
                  mappedPath.isNotEmpty
                      ? '该项目暂无项目级技能，可从技能库勾选添加，或点击「扫描项目目录」导入该项目内的已有技能。'
                      : '该项目暂无项目级技能，可从技能库勾选添加（映射项目目录后将自动同步到项目内）。',
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary,
                  ),
                ),
              )
            else
              WorkspaceResponsiveTileGrid(
                itemCount: projectSkills.length,
                singleColumnPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                itemBuilder: (_, i) => _ProjectSkillRow(
                  skill: projectSkills[i],
                  enabled: skillState.isSkillEnabledInProject(
                    projectSkills[i],
                    project.id,
                    machineId: selectedMid,
                  ),
                  enabledClients: skillState.enabledClientsForSkill(
                    projectSkills[i].id,
                    machineId: selectedMid,
                    scope: kSkillScopeProject,
                    projectId: project.id,
                    managedOnly: selectedMid.isNotEmpty,
                  ),
                  desktopEdit: desktopEdit,
                  busy: busy,
                  onTap: () => unawaited(
                    showSkillDetailPanel(
                      context,
                      skill: projectSkills[i],
                      machineId: selectedMid,
                    ),
                  ),
                  onToggle: (v) => unawaited(
                    _toggleProjectSkill(
                      skillRepo,
                      skillState: skillState,
                      project: project,
                      skill: projectSkills[i],
                      enabled: v,
                      managedAgents: managedAgents,
                    ),
                  ),
                  onRemove: () => unawaited(
                    _removeProjectSkill(
                      skillRepo,
                      skillState: skillState,
                      project: project,
                      skill: projectSkills[i],
                    ),
                  ),
                ),
              ),
          ],
        );

    return Material(
      color: Colors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showTopHeader) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: _closeDrawer,
                    icon: Icon(
                      Icons.close_rounded,
                      size: 19,
                      color: c.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: c.divider),
          ],
          Padding(
            padding: EdgeInsets.fromLTRB(
              widget.embedded ? 22 : 20,
              widget.embedded ? 16 : 14,
              widget.embedded ? 22 : 20,
              12,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                projectHeroHeader,
                const SizedBox(height: 12),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SegmentedToggle<int>(
                    compact: true,
                    value: _tab,
                    options: [
                      const (0, '基础信息'),
                      (1, '关联 MCP (${project.upstreams.length})'),
                      (2, '关联 SKILL (${projectSkills.length})'),
                    ],
                    onChanged: _switchTab,
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Expanded(
            child: QingyaScrollHost(
              builder: (context, scrollCtrl) => SingleChildScrollView(
                controller: scrollCtrl,
                physics: qingyaScrollPhysics(),
                padding: EdgeInsets.fromLTRB(
                  widget.embedded ? 22 : 20,
                  16,
                  widget.embedded ? 22 : 20,
                  24,
                ),
                child: QingyaSharedAxisSwitcher(
                  reverse: _reverseTab,
                  child: KeyedSubtree(
                    key: ValueKey('project-detail-tab-$_tab'),
                    child: switch (_tab) {
                      1 => buildMcpManageTab(),
                      2 => buildSkillManageTab(),
                      _ => buildBasicInfoTab(),
                    },
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProjectLocalRootEditorSheet extends StatefulWidget {
  const _ProjectLocalRootEditorSheet({
    required this.projectTitle,
    required this.machineName,
    required this.initialPath,
    required this.canPickLocalDir,
    this.onBrowseDirectory,
  });

  final String projectTitle;
  final String machineName;
  final String initialPath;
  final bool canPickLocalDir;
  final Future<String?> Function(String initialPath)? onBrowseDirectory;

  @override
  State<_ProjectLocalRootEditorSheet> createState() =>
      _ProjectLocalRootEditorSheetState();
}

class _ProjectLocalRootEditorSheetState
    extends State<_ProjectLocalRootEditorSheet> {
  late final _ctrl = TextEditingController(text: widget.initialPath);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _browse() async {
    final picked = widget.onBrowseDirectory != null
        ? await widget.onBrowseDirectory!(_ctrl.text.trim())
        : await pickLocalDirectory(dialogTitle: '选择项目所在目录');
    if (!mounted || picked == null || picked.isEmpty) return;
    setState(() => _ctrl.text = picked);
  }

  @override
  Widget build(BuildContext context) {
    return QingyaModalScaffold(
      title: '设置项目目录 · ${widget.projectTitle}',
      subtitle: '配置该项目在 ${widget.machineName} 上的本地文件夹路径，留空则解除映射',
      confirmLabel: '保存目录',
      onConfirm: () => Navigator.of(context).pop(_ctrl.text.trim()),
      child: QingyaFormField(
        label: '本地目录路径',
        controller: _ctrl,
        autofocus: true,
        monospace: true,
        hintText: '/home/user/projects/demo 或 D:\\code\\demo',
        trailingButton:
            (widget.canPickLocalDir || widget.onBrowseDirectory != null)
                ? McpSoftActionButton(
                    label: '浏览…',
                    icon: Icons.folder_open_rounded,
                    compact: true,
                    onTap: () => unawaited(_browse()),
                  )
                : null,
      ),
    );
  }
}

/// 同一项目下去重后的技能落盘目录摘要。
class _ProjectSkillDirSummary {
  const _ProjectSkillDirSummary({
    required this.path,
    required this.shortLabel,
    required this.managedCount,
    required this.unmanagedCount,
    required this.agents,
  });

  final String path;
  final String shortLabel;
  final int managedCount;
  final int unmanagedCount;
  final List<String> agents;
}

List<_ProjectSkillDirSummary> _dedupProjectSkillDirs(
  List<SkillClientStatus> clients,
  String projectId, {
  required List<String> managedAgents,
}) {
  final pid = projectId.trim();
  if (pid.isEmpty) return const <_ProjectSkillDirSummary>[];
  final managedSet = managedAgents.map((e) => e.trim().toLowerCase()).toSet();
  final byKey = <String, _ProjectSkillDirSummary>{};

  for (final cl in clients) {
    if (cl.environment != kSkillClientEnvProject ||
        cl.projectId.trim() != pid) {
      continue;
    }
    final rawPath = cl.skillsDir.trim();
    final key = (cl.canonicalDir.trim().isNotEmpty
            ? cl.canonicalDir.trim()
            : rawPath)
        .toLowerCase();
    if (key.isEmpty) continue;
    final peers = <String>{
      cl.clientId.trim().toLowerCase(),
      for (final p in cl.sharedWithClients) p.trim().toLowerCase(),
    }..removeWhere((e) => e.isEmpty);
    final filteredPeers = managedSet.isEmpty
        ? peers
        : peers.where(managedSet.contains).toSet();
    final existing = byKey[key];
    final shortLabel = _shortProjectSkillDirLabel(rawPath);
    if (existing == null) {
      byKey[key] = _ProjectSkillDirSummary(
        path: rawPath,
        shortLabel: shortLabel,
        managedCount: cl.managedCount,
        unmanagedCount: cl.unmanagedCount,
        agents: (filteredPeers.toList()..sort()),
      );
    } else {
      final mergedAgents = <String>{...existing.agents, ...filteredPeers}
          .toList()
        ..sort();
      byKey[key] = _ProjectSkillDirSummary(
        path: existing.path,
        shortLabel: existing.shortLabel,
        managedCount: cl.managedCount > existing.managedCount
            ? cl.managedCount
            : existing.managedCount,
        unmanagedCount: cl.unmanagedCount > existing.unmanagedCount
            ? cl.unmanagedCount
            : existing.unmanagedCount,
        agents: mergedAgents,
      );
    }
  }
  return byKey.values.toList();
}

String _shortProjectSkillDirLabel(String path) {
  final norm = path.replaceAll('\\', '/');
  for (final suffix in const [
    '/.agents/skills',
    '/.claude/skills',
    '/.codex/skills',
    '/.cursor/skills',
    '/.windsurf/skills',
    '/.gemini/skills',
  ]) {
    if (norm.toLowerCase().endsWith(suffix)) {
      return suffix.substring(1);
    }
  }
  final parts = norm.split('/').where((s) => s.isNotEmpty).toList();
  if (parts.length >= 2) {
    return '${parts[parts.length - 2]}/${parts.last}';
  }
  return path;
}

class _ProjectUpstreamRow extends StatelessWidget {
  const _ProjectUpstreamRow({
    required this.svc,
    required this.desktopEdit,
    required this.busy,
    this.onTap,
    required this.onEdit,
    required this.onToggle,
    required this.onDelete,
  });

  final MCPUpstreamTemplate svc;
  final bool desktopEdit;
  final bool busy;
  final VoidCallback? onTap;
  final VoidCallback onEdit;
  final ValueChanged<bool> onToggle;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final icon =
        mcpServiceSemanticIcon(svc.id, svc.displayTitle, svc.transport);
    final endpointHint = svc.isRemote
        ? svc.url
        : [svc.command, ...svc.args].where((e) => e.isNotEmpty).join(' ');

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      hoverColor: c.surfaceSubtle.withValues(alpha: 0.55),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                border: Border.all(color: c.hairline, width: 0.7),
              ),
              child: Icon(
                icon,
                size: 15,
                color: svc.enabled ? c.textSecondary : c.offline,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          svc.displayTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: svc.enabled ? c.textPrimary : c.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        mcpTransportLabel(svc.transport).toUpperCase(),
                        style: qingyaMonoStyle(
                          size: 10,
                          color: c.textTertiary,
                          tabular: false,
                        ),
                      ),
                    ],
                  ),
                  if (endpointHint.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      endpointHint,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: qingyaMonoStyle(
                        size: 11.5,
                        color: c.textTertiary,
                        tabular: false,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (desktopEdit) ...[
              SizedBox(
                height: 26,
                child: Transform.scale(
                  scale: 0.8,
                  child: Switch.adaptive(
                    value: svc.enabled,
                    onChanged: busy ? null : onToggle,
                  ),
                ),
              ),
              IconButton(
                tooltip: '编辑服务',
                visualDensity: VisualDensity.compact,
                onPressed: busy ? null : onEdit,
                icon: Icon(
                  Icons.edit_outlined,
                  size: 16,
                  color: c.textSecondary,
                ),
              ),
              IconButton(
                tooltip: '移除服务',
                visualDensity: VisualDensity.compact,
                onPressed: busy ? null : onDelete,
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 16,
                  color: c.confirm,
                ),
              ),
            ] else
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: c.textTertiary,
              ),
          ],
        ),
      ),
    );
  }
}

class _AddServiceResult {
  const _AddServiceResult.blank()
      : blank = true,
        templates = const <MCPUpstreamTemplate>[];

  const _AddServiceResult.copy(this.templates) : blank = false;

  final bool blank;
  final List<MCPUpstreamTemplate> templates;
}

class _AddServiceCandidate {
  const _AddServiceCandidate({
    required this.template,
    required this.sourceLabel,
  });

  final MCPUpstreamTemplate template;
  final String sourceLabel;
}

class _AddProjectServiceSheet extends StatefulWidget {
  const _AddProjectServiceSheet({
    required this.project,
    required this.globalServices,
    required this.localServices,
    required this.existingIds,
    required this.machineName,
  });

  final MCPProject project;
  final List<MCPUpstreamTemplate> globalServices;
  final List<MCPUpstreamTemplate> localServices;
  final Set<String> existingIds;
  final String machineName;

  @override
  State<_AddProjectServiceSheet> createState() =>
      _AddProjectServiceSheetState();
}

class _AddProjectServiceSheetState extends State<_AddProjectServiceSheet> {
  final Set<String> _selected = {};

  List<_AddServiceCandidate> _candidates() {
    final seen = <String>{};
    final out = <_AddServiceCandidate>[];
    for (final t in widget.globalServices) {
      if (t.id.isEmpty || !seen.add(t.id)) continue;
      out.add(_AddServiceCandidate(template: t, sourceLabel: '全局共享'));
    }
    final localLabel = widget.machineName.trim().isEmpty
        ? '本机专属'
        : '本机专属 · ${widget.machineName.trim()}';
    for (final t in widget.localServices) {
      if (t.id.isEmpty || !seen.add(t.id)) continue;
      out.add(_AddServiceCandidate(template: t, sourceLabel: localLabel));
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final title = widget.project.name.trim().isNotEmpty
        ? widget.project.name.trim()
        : widget.project.id;
    final candidates = _candidates();
    final copiedLocal = _selected.any(
      (id) => widget.localServices.any((t) => t.id == id),
    );

    return QingyaModalScaffold(
      title: '添加专属服务 · $title',
      subtitle: '勾选已有服务复制一份到该项目，无需重新填写命令与密钥',
      scrollable: false,
      bodyPadding: EdgeInsets.zero,
      footerLeading: Align(
        alignment: Alignment.centerLeft,
        child: McpSoftActionButton(
          label: '新建空白服务',
          icon: Icons.note_add_outlined,
          compact: true,
          onTap: () =>
              Navigator.of(context).pop(const _AddServiceResult.blank()),
        ),
      ),
      confirmLabel:
          _selected.isEmpty ? '添加选中' : '添加选中（${_selected.length}）',
      onConfirm: _selected.isEmpty
          ? null
          : () => Navigator.of(context).pop(
                _AddServiceResult.copy([
                  for (final cand in candidates)
                    if (_selected.contains(cand.template.id)) cand.template,
                ]),
              ),
      child: candidates.isEmpty
          ? Padding(
              padding: const EdgeInsets.fromLTRB(22, 24, 22, 24),
              child: Text(
                '暂无可复制的已有服务，可点击左下角直接新建空白服务。',
                style: TextStyle(fontSize: 12.5, color: c.textTertiary),
              ),
            )
          : ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              children: [
                for (final cand in candidates)
                  _AddServiceRow(
                    candidate: cand,
                    selected: _selected.contains(cand.template.id),
                    alreadyAdded: widget.existingIds.contains(cand.template.id),
                    onToggle: () => setState(() {
                      final id = cand.template.id;
                      if (!_selected.remove(id)) _selected.add(id);
                    }),
                  ),
                if (copiedLocal)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(6, 10, 6, 2),
                    child: Text(
                      '提示：本机专属服务复制后会成为跨设备的项目配置，其他设备若缺少同名命令将无法启动。',
                      style: TextStyle(fontSize: 11.5, color: c.working),
                    ),
                  ),
              ],
            ),
    );
  }
}

class _AddServiceRow extends StatelessWidget {
  const _AddServiceRow({
    required this.candidate,
    required this.selected,
    required this.alreadyAdded,
    required this.onToggle,
  });

  final _AddServiceCandidate candidate;
  final bool selected;
  final bool alreadyAdded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final svc = candidate.template;
    final icon =
        mcpServiceSemanticIcon(svc.id, svc.displayTitle, svc.transport);
    final endpointHint = svc.isRemote
        ? svc.url
        : [svc.command, ...svc.args].where((e) => e.isNotEmpty).join(' ');

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      hoverColor: c.surfaceSubtle.withValues(alpha: 0.5),
      onTap: alreadyAdded ? null : onToggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Icon(icon, size: 15, color: c.textSecondary),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          svc.displayTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: alreadyAdded
                                ? c.textTertiary
                                : c.textPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        mcpTransportLabel(svc.transport).toUpperCase(),
                        style: qingyaMonoStyle(
                          size: 10,
                          color: c.textTertiary,
                          tabular: false,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      candidate.sourceLabel,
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
              ),
            ),
            const SizedBox(width: 8),
            if (alreadyAdded)
              Text(
                '已添加',
                style: TextStyle(fontSize: 11.5, color: c.textTertiary),
              )
            else
              Checkbox(
                value: selected,
                visualDensity: VisualDensity.compact,
                onChanged: (_) => onToggle(),
              ),
          ],
        ),
      ),
    );
  }
}

class _ProjectSkillRow extends StatelessWidget {
  const _ProjectSkillRow({
    required this.skill,
    required this.enabled,
    required this.enabledClients,
    required this.desktopEdit,
    required this.busy,
    required this.onTap,
    required this.onToggle,
    required this.onRemove,
  });

  final SkillRecord skill;
  final bool enabled;
  final List<String> enabledClients;
  final bool desktopEdit;
  final bool busy;
  final VoidCallback onTap;
  final ValueChanged<bool> onToggle;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      hoverColor: c.surfaceSubtle.withValues(alpha: 0.55),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                border: Border.all(color: c.hairline, width: 0.7),
              ),
              child: Icon(
                Icons.auto_awesome_outlined,
                size: 15,
                color: enabled ? c.textSecondary : c.offline,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          skill.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: enabled ? c.textPrimary : c.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        skill.slug,
                        style: qingyaMonoStyle(
                          size: 10.5,
                          color: c.textTertiary,
                          tabular: false,
                        ),
                      ),
                    ],
                  ),
                  if (skill.description.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      skill.description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ],
              ),
            ),
            if (enabledClients.isNotEmpty) ...[
              const SizedBox(width: 8),
              Wrap(
                spacing: 4,
                children: [
                  for (final cid in enabledClients.take(4))
                    Tooltip(
                      message: skillClientDisplayName(cid),
                      child: AgentIcon(
                        agent: skillClientAgentSlug(cid),
                        size: 14,
                        framed: true,
                      ),
                    ),
                  if (enabledClients.length > 4)
                    McpTagPill(
                      label: '+${enabledClients.length - 4}',
                      color: c.textSecondary,
                      background: c.surfaceSubtle,
                    ),
                ],
              ),
            ],
            const SizedBox(width: 8),
            SizedBox(
              height: 26,
              child: Transform.scale(
                scale: 0.8,
                child: Switch.adaptive(
                  value: enabled,
                  onChanged: busy ? null : onToggle,
                ),
              ),
            ),
            if (desktopEdit)
              IconButton(
                tooltip: '从项目移除',
                visualDensity: VisualDensity.compact,
                onPressed: busy ? null : onRemove,
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 16,
                  color: c.confirm,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _AddProjectSkillResult {
  const _AddProjectSkillResult({
    required this.skillIds,
    required this.clientIds,
  });

  final List<String> skillIds;
  final List<String> clientIds;
}

class _AddProjectSkillSheet extends StatefulWidget {
  const _AddProjectSkillSheet({
    required this.project,
    required this.allSkills,
    required this.existingSkillIds,
    required this.managedAgents,
    required this.onJumpToAgents,
  });

  final MCPProject project;
  final List<SkillRecord> allSkills;
  final Set<String> existingSkillIds;
  final List<String> managedAgents;
  final VoidCallback onJumpToAgents;

  @override
  State<_AddProjectSkillSheet> createState() => _AddProjectSkillSheetState();
}

class _AddProjectSkillSheetState extends State<_AddProjectSkillSheet> {
  final _searchCtrl = TextEditingController();
  final Set<String> _pickedSkills = <String>{};
  late final Set<String> _pickedClients =
      Set<String>.from(widget.managedAgents);

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final title = widget.project.name.trim().isNotEmpty
        ? widget.project.name
        : widget.project.id;
    final q = _searchCtrl.text.trim().toLowerCase();
    final filtered = widget.allSkills.where((s) {
      if (q.isEmpty) return true;
      return s.searchHaystack.contains(q);
    }).toList();

    return QingyaModalScaffold(
      title: '添加项目级技能 · $title',
      subtitle: '从技能库勾选要投放到该项目的技能，并选择当前设备已开启技能同步的编码代理',
      scrollable: false,
      bodyPadding: EdgeInsets.zero,
      showFooter: widget.managedAgents.isNotEmpty,
      confirmLabel: '确认添加 (${_pickedSkills.length})',
      confirmIcon: Icons.check_rounded,
      onConfirm: (_pickedSkills.isEmpty || _pickedClients.isEmpty)
          ? null
          : () => Navigator.of(context).pop(
                _AddProjectSkillResult(
                  skillIds: _pickedSkills.toList(),
                  clientIds: _pickedClients.toList(),
                ),
              ),
      child: widget.managedAgents.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: EmptyState(
                  compact: true,
                  icon: Icons.cable_outlined,
                  title: '当前设备尚未开启代理技能同步',
                  subtitle: '请先在「代理」页添加编码代理并开启技能同步，再为项目分配项目级技能。',
                  action: McpSoftActionButton(
                    label: '前往代理页',
                    icon: Icons.arrow_forward_rounded,
                    primary: true,
                    compact: true,
                    onTap: widget.onJumpToAgents,
                  ),
                ),
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      QingyaFormField(
                        label: '',
                        controller: _searchCtrl,
                        hintText: '搜索技能名称或标识…',
                        onChanged: (_) => setState(() {}),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            '目标代理：',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textTertiary,
                            ),
                          ),
                          for (final cid in widget.managedAgents)
                            FilterPill(
                              label: skillClientDisplayName(cid),
                              agent: skillClientAgentSlug(cid),
                              selected: _pickedClients.contains(cid),
                              onTap: () => setState(() {
                                if (_pickedClients.contains(cid)) {
                                  _pickedClients.remove(cid);
                                } else {
                                  _pickedClients.add(cid);
                                }
                              }),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: filtered.isEmpty
                      ? Center(
                          child: Text(
                            widget.allSkills.isEmpty
                                ? '技能库尚为空，请先在技能页添加技能'
                                : '没有匹配的技能',
                            style:
                                TextStyle(fontSize: 13, color: c.textTertiary),
                          ),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.fromLTRB(20, 4, 20, 14),
                          itemCount: filtered.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 6),
                          itemBuilder: (context, idx) {
                            final sk = filtered[idx];
                            final already =
                                widget.existingSkillIds.contains(sk.id);
                            final selected =
                                already || _pickedSkills.contains(sk.id);
                            return InkWell(
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.sm),
                              onTap: already
                                  ? null
                                  : () => setState(() {
                                        if (_pickedSkills.contains(sk.id)) {
                                          _pickedSkills.remove(sk.id);
                                        } else {
                                          _pickedSkills.add(sk.id);
                                        }
                                      }),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 11,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: selected
                                      ? (c.isDark
                                          ? c.card
                                          : c.surfaceSubtle.withValues(
                                              alpha: 0.92,
                                            ))
                                      : c.surfaceSubtle.withValues(alpha: 0.45),
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.sm),
                                  border: Border.all(
                                    color: selected
                                        ? c.textPrimary.withValues(alpha: 0.45)
                                        : c.hairline,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            sk.displayName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                              color: c.textPrimary,
                                            ),
                                          ),
                                          if (sk.description.isNotEmpty) ...[
                                            const SizedBox(height: 2),
                                            Text(
                                              sk.description,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: c.textTertiary,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    if (already)
                                      Text(
                                        '已添加',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: c.textTertiary,
                                        ),
                                      )
                                    else
                                      Checkbox(
                                        value: selected,
                                        visualDensity: VisualDensity.compact,
                                        onChanged: (_) => setState(() {
                                          if (_pickedSkills.contains(sk.id)) {
                                            _pickedSkills.remove(sk.id);
                                          } else {
                                            _pickedSkills.add(sk.id);
                                          }
                                        }),
                                      ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
    );
  }
}
