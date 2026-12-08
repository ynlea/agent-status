import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../empty_state.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';

/// Tab 2：项目隔离与当前设备的目录映射（与全站统一轻芽卡片与柔和按钮风格）。
class McpProjectsTab extends ConsumerWidget {
  const McpProjectsTab({
    super.key,
    required this.state,
    required this.machine,
  });

  final McpGatewayState state;
  final MCPMachineOverviewItem? machine;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final projects = state.config?.projects ?? const <MCPProject>[];
    final currentMachine = machine;
    final detail = currentMachine == null
        ? null
        : state.detailFor(currentMachine.machineId);
    final projectRoots =
        detail?.override.projectRoots ?? const <String, String>{};

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const McpDesktopOnlyHintCard(
            compact: true,
            title: '项目编辑请在桌面端操作',
            subtitle: '手机端可查看项目清单；新增项目与设置本机目录映射请在轻芽桌面端操作。',
          ),
          const SizedBox(height: 12),
        ],
        DashboardCard(
          title: '工作区项目（${projects.length}）',
          subtitle: '可选功能：把项目专属工具按目录隔离，日常不需要隔离可直接用「服务」里的共享工具',
          trailing: desktopEdit
              ? McpSoftActionButton(
                  label: '新建项目',
                  icon: Icons.add_rounded,
                  compact: true,
                  onTap: () async {
                    final created = await showMcpProjectEditorSheet(context);
                    if (created != null) {
                      await repo.upsertProject(created);
                    }
                  },
                )
              : null,
          child: projects.isEmpty
              ? const EmptyState(
                  compact: true,
                  icon: Icons.folder_open_rounded,
                  title: '暂无隔离项目',
                  subtitle: '只有当你希望某些工具仅在特定代码仓库生效时，才需要新建项目。',
                )
              : Column(
                  children: [
                    for (var i = 0; i < projects.length; i++) ...[
                      if (i > 0) Divider(height: 1, color: c.divider),
                      _ProjectCleanRow(
                        project: projects[i],
                        machine: currentMachine,
                        localPath: projectRoots[projects[i].id] ?? '',
                        desktopEdit: desktopEdit,
                        busy: state.busyHint != null,
                        onEditProject: () async {
                          final edited = await showMcpProjectEditorSheet(
                            context,
                            initial: projects[i],
                          );
                          if (edited != null) {
                            await repo.upsertProject(edited);
                          }
                        },
                        onEditLocalPath: (currentMachine != null && detail != null)
                            ? () => _editLocalRoot(
                                  context,
                                  repo,
                                  machine: currentMachine,
                                  detail: detail,
                                  project: projects[i],
                                  currentPath:
                                      projectRoots[projects[i].id] ?? '',
                                )
                            : null,
                        onDelete: () =>
                            unawaited(repo.deleteProject(projects[i].id)),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  Future<void> _editLocalRoot(
    BuildContext context,
    McpGatewayRepository repo, {
    required MCPMachineOverviewItem machine,
    required MCPMachineDetailResponse detail,
    required MCPProject project,
    required String currentPath,
  }) async {
    final ctrl = TextEditingController(text: currentPath);
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          '设置本机目录 · ${project.name.isEmpty ? project.id : project.name}',
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '填写 ${machine.machineName} 上该项目对应的文件夹路径：',
              style: TextStyle(fontSize: 12.5, color: ctx.qingya.textSecondary),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '例如 /home/user/projects/demo 或 D:\\code\\demo',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          McpSoftActionButton(
            label: '保存',
            primary: true,
            compact: true,
            onTap: () => Navigator.of(ctx).pop(ctrl.text.trim()),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (saved == null) return;
    final nextRoots = Map<String, String>.from(detail.override.projectRoots);
    if (saved.isEmpty) {
      nextRoots.remove(project.id);
    } else {
      nextRoots[project.id] = saved;
    }
    await repo.upsertDeviceOverride(
      MCPDeviceOverride(
        machineId: detail.override.machineId,
        enabled: detail.override.enabled,
        listenHost: detail.override.listenHost,
        listenPort: detail.override.listenPort,
        serverKey: detail.override.serverKey,
        projectRoots: nextRoots,
        upstreamOverrides: detail.override.upstreamOverrides,
        localUpstreams: detail.override.localUpstreams,
      ),
    );
  }
}

class _ProjectCleanRow extends StatelessWidget {
  const _ProjectCleanRow({
    required this.project,
    required this.machine,
    required this.localPath,
    required this.desktopEdit,
    required this.busy,
    required this.onEditProject,
    required this.onEditLocalPath,
    required this.onDelete,
  });

  final MCPProject project;
  final MCPMachineOverviewItem? machine;
  final String localPath;
  final bool desktopEdit;
  final bool busy;
  final VoidCallback onEditProject;
  final VoidCallback? onEditLocalPath;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final title = project.name.trim().isNotEmpty ? project.name : project.id;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 11),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          McpStatusDot(color: localPath.isNotEmpty ? c.done : c.primary),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  [
                    '${project.upstreams.length} 个专属服务',
                    if (machine != null)
                      localPath.isNotEmpty
                          ? '${machine!.machineName}: $localPath'
                          : '${machine!.machineName}: 未映射目录',
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ],
            ),
          ),
          if (desktopEdit && onEditLocalPath != null) ...[
            McpSoftActionButton(
              label: localPath.isEmpty ? '映射目录' : '改目录',
              compact: true,
              onTap: busy ? null : onEditLocalPath,
            ),
            const SizedBox(width: 4),
          ],
          if (desktopEdit)
            IconButton(
              tooltip: '编辑项目',
              visualDensity: VisualDensity.compact,
              onPressed: busy ? null : onEditProject,
              icon: const Icon(Icons.edit_outlined, size: 17),
            ),
          if (desktopEdit)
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
      ),
    );
  }
}
