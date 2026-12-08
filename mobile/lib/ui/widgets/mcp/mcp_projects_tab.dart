import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../empty_state.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';
import 'mcp_service_detail_sheet.dart';

/// Tab 3（工作区项目）：按当前选中设备展示隔离项目与本机目录映射。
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

class _McpProjectsTabState extends ConsumerState<McpProjectsTab> {
  final Set<String> _collapsedProjects = {};
  String _lastHydrateMachineId = '';

  MCPMachineOverviewItem? _activeMachine() {
    if (widget.machine != null) return widget.machine;
    final all = collectKnownMcpMachines(widget.state);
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

  Future<void> _createProject() async {
    if (widget.onCreateProject != null) {
      widget.onCreateProject!();
      return;
    }
    final created = await showMcpProjectEditorSheet(context);
    if (created != null) {
      await ref.read(mcpGatewayRepositoryProvider.notifier).upsertProject(
            created,
          );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final projects = widget.state.config?.projects ?? const <MCPProject>[];
    final targetMachine = _activeMachine();
    final scopedMachines = targetMachine == null
        ? const <MCPMachineOverviewItem>[]
        : [targetMachine];
    final busy = widget.state.busyHint != null;

    // 收集当前设备本地专属服务，供添加项目专属服务时快速复制。
    final allLocalServices = <MCPUpstreamTemplate>[
      if (targetMachine != null)
        ...(resolveMachineOverride(widget.state, targetMachine.machineId)
                ?.localUpstreams ??
            const <MCPUpstreamTemplate>[]),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const McpDesktopOnlyHintCard(
            compact: true,
            title: '项目编辑请在桌面端操作',
            subtitle: '手机端可查看项目清单与专属服务；新增项目、专属服务与目录映射请在轻芽桌面端操作。',
          ),
          const SizedBox(height: 12),
        ],
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 0, 2, 12),
          child: Text(
            '工作区项目（${projects.length}） · 按代码仓库隔离专属工具与禁用规则',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: c.textSecondary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
        if (projects.isEmpty)
          DashboardCard(
            child: EmptyState(
              compact: true,
              icon: Icons.folder_open_rounded,
              title: '暂无隔离项目',
              subtitle: '只有当你希望某些工具仅在特定代码仓库生效时，才需要新建项目。',
              action: desktopEdit
                  ? FilledButton.icon(
                      onPressed: busy ? null : () => unawaited(_createProject()),
                      icon: const Icon(Icons.add_rounded, size: 17),
                      label: const Text('新建项目'),
                    )
                  : null,
            ),
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < projects.length; i++) ...[
                if (i > 0) const SizedBox(height: 12),
                _ProjectCard(
                  project: projects[i],
                  machineRoots: [
                    for (final m in scopedMachines)
                      (
                        machine: m,
                        path: resolveMachineOverride(widget.state, m.machineId)
                                ?.projectRoots[projects[i].id] ??
                            '',
                      ),
                  ],
                  expanded: !_collapsedProjects.contains(projects[i].id),
                  desktopEdit: desktopEdit,
                  busy: busy,
                  onToggleExpand: () => setState(() {
                    final pid = projects[i].id;
                    if (_collapsedProjects.contains(pid)) {
                      _collapsedProjects.remove(pid);
                    } else {
                      _collapsedProjects.add(pid);
                    }
                  }),
                  onEditProject: () async {
                    final edited = await showMcpProjectEditorSheet(
                      context,
                      initial: projects[i],
                    );
                    if (edited != null) {
                      await repo.upsertProject(edited);
                    }
                  },
                  onAddService: () async {
                    await _addService(
                      repo,
                      project: projects[i],
                      globalServices: widget.state.config?.upstreams ??
                          const <MCPUpstreamTemplate>[],
                      localServices: allLocalServices,
                      machineName: targetMachine?.machineName ?? '设备专属',
                    );
                  },
                  onEditService: (svc) async {
                    final edited = await showMcpUpstreamEditorSheet(
                      context,
                      initial: svc,
                      scope: projects[i].id,
                      sheetTitle: '编辑项目服务 · ${svc.displayTitle}',
                    );
                    if (edited != null) {
                      await repo.upsertProjectUpstream(projects[i].id, edited);
                    }
                  },
                  onToggleService: (svc, enabled) => unawaited(
                    repo.toggleProjectUpstream(projects[i].id, svc, enabled),
                  ),
                  onOpenServiceDetail: targetMachine == null
                      ? null
                      : (svc) => unawaited(
                            showMcpServiceDetailSheet(
                              context,
                              machineId: targetMachine.machineId,
                              machineName: targetMachine.machineName,
                              serviceId: mcpServiceId(projects[i].id, svc.id),
                              upstreamId: svc.id,
                              isLocalOnly: false,
                              machineOnline: targetMachine.online,
                            ),
                          ),
                  onDeleteService: (svc) async {
                    final ok = await showMcpConfirmDialog(
                      context,
                      title: '删除项目服务',
                      message:
                          '确定从项目「${projects[i].name.isNotEmpty ? projects[i].name : projects[i].id}」移除服务「${svc.displayTitle}」吗？',
                    );
                    if (ok) {
                      await repo.deleteProjectUpstream(projects[i].id, svc.id);
                    }
                  },
                  onEditMachinePath: (m, currentPath) {
                    final ov = resolveMachineOverride(widget.state, m.machineId) ??
                        MCPDeviceOverride(machineId: m.machineId);
                    unawaited(
                      _editLocalRoot(
                        context,
                        repo,
                        machine: m,
                        override: ov,
                        project: projects[i],
                        currentPath: currentPath,
                      ),
                    );
                  },
                  onDelete: () async {
                    final title = projects[i].name.trim().isNotEmpty
                        ? projects[i].name
                        : projects[i].id;
                    final ok = await showMcpConfirmDialog(
                      context,
                      title: '删除项目',
                      message:
                          '确定删除项目「$title」及其 ${projects[i].upstreams.length} 个专属服务配置吗？此操作不可撤销。',
                    );
                    if (ok) {
                      await repo.deleteProject(projects[i].id);
                    }
                  },
                ),
              ],
            ],
          ),
      ],
    );
  }

  /// 添加专属服务：优先从已有全局/本机服务复制，保留新建空白服务的入口。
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
    if (picked == null) return;
    if (!mounted) return;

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

  Future<void> _editLocalRoot(
    BuildContext context,
    McpGatewayRepository repo, {
    required MCPMachineOverviewItem machine,
    required MCPDeviceOverride override,
    required MCPProject project,
    required String currentPath,
  }) async {
    final ctrl = TextEditingController(text: currentPath);
    final saved = await showQingyaAdaptiveSheet<String>(
      context: context,
      desktopMaxWidth: 460,
      builder: (ctx) {
        final c = ctx.qingya;
        final title = project.name.isEmpty ? project.id : project.name;
        return Material(
          type: MaterialType.transparency,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '设置本机目录 · $title',
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '填写 ${machine.machineName} 上该项目对应的文件夹路径',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: const Icon(Icons.close_rounded, size: 18),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  style: qingyaMonoStyle(
                    size: 12.5,
                    color: c.textPrimary,
                    tabular: false,
                  ),
                  decoration: const InputDecoration(
                    labelText: '本机绝对路径（留空则解除映射）',
                    hintText: '/home/user/projects/demo 或 D:\\code\\demo',
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
                      child: const Text('保存目录'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
    ctrl.dispose();
    if (saved == null) return;
    final nextRoots = Map<String, String>.from(override.projectRoots);
    if (saved.isEmpty) {
      nextRoots.remove(project.id);
    } else {
      nextRoots[project.id] = saved;
    }
    await repo.upsertDeviceOverride(
      override.copyWith(projectRoots: nextRoots),
    );
  }
}

typedef _ProjectMachineRoot = ({MCPMachineOverviewItem machine, String path});

class _ProjectCard extends StatelessWidget {
  const _ProjectCard({
    required this.project,
    required this.machineRoots,
    required this.expanded,
    required this.desktopEdit,
    required this.busy,
    required this.onToggleExpand,
    required this.onEditProject,
    required this.onAddService,
    required this.onEditService,
    required this.onToggleService,
    required this.onOpenServiceDetail,
    required this.onDeleteService,
    required this.onEditMachinePath,
    required this.onDelete,
  });

  final MCPProject project;
  final List<_ProjectMachineRoot> machineRoots;
  final bool expanded;
  final bool desktopEdit;
  final bool busy;
  final VoidCallback onToggleExpand;
  final VoidCallback onEditProject;
  final VoidCallback onAddService;
  final ValueChanged<MCPUpstreamTemplate> onEditService;
  final void Function(MCPUpstreamTemplate svc, bool enabled) onToggleService;
  final ValueChanged<MCPUpstreamTemplate>? onOpenServiceDetail;
  final ValueChanged<MCPUpstreamTemplate> onDeleteService;
  final void Function(MCPMachineOverviewItem machine, String currentPath)
      onEditMachinePath;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final title = project.name.trim().isNotEmpty ? project.name : project.id;
    final accent = parseMcpHexColor(project.color) ?? c.done;
    final singleRoot = machineRoots.length == 1 ? machineRoots.first : null;
    final mappedCount = machineRoots.where((r) => r.path.isNotEmpty).length;

    final cardBody = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          hoverColor: c.surfaceSubtle.withValues(alpha: 0.45),
          onTap: onToggleExpand,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 36,
                  height: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: c.isDark ? 0.18 : 0.12),
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  ),
                  child: Icon(Icons.folder_rounded, size: 18, color: accent),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          McpTagPill(
                            label: '${project.upstreams.length} 服务',
                            color: accent,
                            background: accent.withValues(
                              alpha: c.isDark ? 0.16 : 0.10,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        [
                          if (singleRoot != null)
                            singleRoot.path.isNotEmpty
                                ? '${singleRoot.machine.machineName}: ${singleRoot.path}'
                                : '${singleRoot.machine.machineName}: 未映射目录'
                          else if (machineRoots.isNotEmpty)
                            '已映射 $mappedCount/${machineRoots.length} 台设备目录',
                          if (project.disabledTools.isNotEmpty)
                            '禁用 ${project.disabledTools.length} 项工具',
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                if (desktopEdit && singleRoot != null) ...[
                  const SizedBox(width: 8),
                  McpSoftActionButton(
                    label: singleRoot.path.isEmpty ? '映射目录' : '改目录',
                    compact: true,
                    onTap: busy
                        ? null
                        : () => onEditMachinePath(
                              singleRoot.machine,
                              singleRoot.path,
                            ),
                  ),
                ],
                if (desktopEdit) ...[
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: '编辑项目',
                    visualDensity: VisualDensity.compact,
                    onPressed: busy ? null : onEditProject,
                    icon: const Icon(Icons.edit_outlined, size: 17),
                  ),
                  IconButton(
                    tooltip: '删除项目',
                    visualDensity: VisualDensity.compact,
                    onPressed: busy ? null : onDelete,
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      size: 17,
                      color: c.confirm,
                    ),
                  ),
                ],
                Icon(
                  expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 18,
                  color: c.textTertiary,
                ),
              ],
            ),
          ),
        ),
        if (expanded) ...[
          Divider(height: 1, color: c.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 14, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (machineRoots.length > 1) ...[
                  Text(
                    '各设备目录映射',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.textTertiary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    ),
                    child: Column(
                      children: [
                        for (var idx = 0; idx < machineRoots.length; idx++) ...[
                          if (idx > 0) Divider(height: 14, color: c.divider),
                          Row(
                            children: [
                              McpStatusDot(
                                color: machineRoots[idx].machine.online
                                    ? c.done
                                    : c.offline,
                                size: 6.5,
                              ),
                              const SizedBox(width: 7),
                              ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxWidth: 120),
                                child: Text(
                                  machineRoots[idx].machine.machineName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  machineRoots[idx].path.isNotEmpty
                                      ? machineRoots[idx].path
                                      : '未映射目录',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: qingyaMonoStyle(
                                    size: 11.5,
                                    color: machineRoots[idx].path.isNotEmpty
                                        ? c.textSecondary
                                        : c.textTertiary,
                                    tabular: false,
                                  ),
                                ),
                              ),
                              if (desktopEdit) ...[
                                const SizedBox(width: 8),
                                McpSoftActionButton(
                                  label: machineRoots[idx].path.isEmpty
                                      ? '映射目录'
                                      : '改目录',
                                  compact: true,
                                  onTap: busy
                                      ? null
                                      : () => onEditMachinePath(
                                            machineRoots[idx].machine,
                                            machineRoots[idx].path,
                                          ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                ],
                Row(
                  children: [
                    Text(
                      '项目专属服务',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textTertiary,
                      ),
                    ),
                    const Spacer(),
                    if (desktopEdit)
                      McpSoftActionButton(
                        label: '添加专属服务',
                        icon: Icons.add_rounded,
                        compact: true,
                        onTap: busy ? null : onAddService,
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (project.upstreams.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      '该项目暂无专属服务，将仅继承全局共享服务与禁用规则。',
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    ),
                  )
                else
                  Column(
                    children: [
                      for (var i = 0; i < project.upstreams.length; i++) ...[
                        if (i > 0) Divider(height: 1, color: c.divider),
                        _ProjectUpstreamRow(
                          svc: project.upstreams[i],
                          desktopEdit: desktopEdit,
                          busy: busy,
                          onTap: onOpenServiceDetail != null
                              ? () => onOpenServiceDetail!(project.upstreams[i])
                              : null,
                          onEdit: () => onEditService(project.upstreams[i]),
                          onToggle: (v) =>
                              onToggleService(project.upstreams[i], v),
                          onDelete: () => onDeleteService(project.upstreams[i]),
                        ),
                      ],
                    ],
                  ),
              ],
            ),
          ),
        ],
      ],
    );

    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
        boxShadow: c.cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: c.isDark
          ? Stack(
              children: [
                cardBody,
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: IgnorePointer(
                    child: Container(height: 1, color: c.topHighlight),
                  ),
                ),
              ],
            )
          : cardBody,
    );
  }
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
    final icon = mcpServiceSemanticIcon(svc.id, svc.displayTitle, svc.transport);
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
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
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
              Switch(
                value: svc.enabled,
                onChanged: busy ? null : onToggle,
              ),
              IconButton(
                tooltip: '编辑服务',
                visualDensity: VisualDensity.compact,
                onPressed: busy ? null : onEdit,
                icon: const Icon(Icons.edit_outlined, size: 16),
              ),
              IconButton(
                tooltip: '删除服务',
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

/// 添加专属服务的选择结果：新建空白服务，或复制若干已有服务到当前项目。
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

/// 添加专属服务面板：从全局/本机已有服务复制，或新建空白服务。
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

    return Material(
      type: MaterialType.transparency,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 12, 14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '添加专属服务 · $title',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '勾选已有服务复制一份到该项目，无需重新填写命令与密钥',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          if (candidates.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 22, 20, 22),
              child: Text(
                '暂无可复制的已有服务，可直接新建空白服务。',
                style: TextStyle(fontSize: 12.5, color: c.textTertiary),
              ),
            )
          else
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                children: [
                  for (final cand in candidates)
                    _AddServiceRow(
                      candidate: cand,
                      selected: _selected.contains(cand.template.id),
                      alreadyAdded:
                          widget.existingIds.contains(cand.template.id),
                      onToggle: () => setState(() {
                        final id = cand.template.id;
                        if (!_selected.remove(id)) _selected.add(id);
                      }),
                    ),
                  if (copiedLocal)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(6, 10, 6, 2),
                      child: Text(
                        '注意：本机专属服务复制后会变成跨设备的项目模板，'
                        '其他设备缺少同名命令时会启动失败。',
                        style: TextStyle(fontSize: 11.5, color: c.working),
                      ),
                    ),
                ],
              ),
            ),
          Divider(height: 1, color: c.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            child: Row(
              children: [
                TextButton.icon(
                  onPressed: () => Navigator.of(context)
                      .pop(const _AddServiceResult.blank()),
                  icon: const Icon(Icons.note_add_outlined, size: 17),
                  label: const Text('新建空白服务'),
                ),
                const Spacer(),
                FilledButton(
                  onPressed: _selected.isEmpty
                      ? null
                      : () => Navigator.of(context).pop(
                            _AddServiceResult.copy([
                              for (final cand in candidates)
                                if (_selected.contains(cand.template.id))
                                  cand.template,
                            ]),
                          ),
                  child: Text(
                    _selected.isEmpty ? '添加选中' : '添加选中（${_selected.length}）',
                  ),
                ),
              ],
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
    final icon = mcpServiceSemanticIcon(svc.id, svc.displayTitle, svc.transport);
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
