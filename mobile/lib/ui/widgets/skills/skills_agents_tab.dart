import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/desktop_only_hint_card.dart';
import '../common/glass_surface.dart';
import '../empty_state.dart';
import '../mcp/mcp_common_widgets.dart';
import 'skill_common_widgets.dart';

/// Tab 3（代理目录）：镜像 `McpClientsTab`，按卡片网格展示本机检测到的全部编码代理
/// （含 Orca 多账号与 WSL 分组标签）、技能目录路径、落盘策略、纳管统计、自定义目录与滚动快照回滚。
class SkillsAgentsTab extends ConsumerWidget {
  const SkillsAgentsTab({
    super.key,
    required this.state,
    required this.machine,
  });

  final SkillState state;
  final SkillMachineStatus? machine;

  Future<void> _openCustomClientDialog(
    BuildContext context, {
    SkillCustomClientConfig? existing,
  }) async {
    await showQingyaAdaptiveSheet<bool>(
      context: context,
      desktopMaxWidth: 500,
      builder: (_) => _CustomSkillClientDialog(existing: existing),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final desktopEdit = isSkillDesktopEditMode(context);
    final repo = ref.read(skillRepositoryProvider.notifier);
    final target = machine;

    if (target == null) {
      return const DashboardCard(
        child: EmptyState(
          compact: true,
          icon: Icons.devices_other_rounded,
          title: '暂无可管理设备',
          subtitle: '请先在设备页配对电脑后再查看本机编码代理技能目录。',
        ),
      );
    }

    final scan = state.scanResults[target.machineId];
    final clients = (target.clients.isNotEmpty)
        ? target.clients
        : (scan?.clients ?? const <SkillClientStatus>[]);
    final customClients = state.settings.customClients;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const QingyaDesktopOnlyHintCard(
            compact: true,
            title: '代理目录策略与回滚请在桌面端操作',
            message: '手机端可查看各代理的技能目录路径、Orca/WSL 环境分组与纳管统计。',
          ),
          const SizedBox(height: 12),
        ],
        DashboardCard(
          title: '本机中央受管库',
          subtitle: target.centralStoreDir.isNotEmpty
              ? target.centralStoreDir
              : '~/.qingya/skills',
          trailing: Wrap(
            spacing: 8,
            children: [
              SkillSyncStatePill(syncState: target.syncState),
              McpSoftActionButton(
                label: '快照回滚 (${target.snapshotCount})',
                icon: Icons.history_rounded,
                compact: true,
                onTap: () => unawaited(
                  showSkillSnapshotsSheet(
                    context,
                    ref,
                    machineId: target.machineId,
                    machineName: target.displayName,
                  ),
                ),
              ),
            ],
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              McpTagPill(
                label: '已纳管 ${target.managedSkillCount}',
                color: c.primary,
                background: c.primarySoft,
              ),
              McpTagPill(
                label: '已投影 ${target.deployedCount}',
                color: c.done,
                background: c.doneSoft,
              ),
              McpTagPill(
                label: '未纳管 ${target.unmanagedCount}',
                color: target.unmanagedCount > 0 ? c.working : c.textSecondary,
                background: target.unmanagedCount > 0
                    ? c.workingSoft
                    : c.surfaceSubtle,
              ),
              if (target.hasConflicts)
                McpTagPill(
                  label: '冲突 ${target.conflictCount}',
                  color: c.confirm,
                  background: c.confirmSoft,
                ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (clients.isEmpty)
          DashboardCard(
            child: EmptyState(
              compact: true,
              icon: Icons.radar_rounded,
              title: '尚未检测到代理技能目录',
              subtitle: '点击「重新扫描」探测本机编码代理、Orca 多账号与 WSL 目录。',
              action: target.online
                  ? McpSoftActionButton(
                      label: '重新扫描',
                      icon: Icons.radar_rounded,
                      primary: true,
                      compact: true,
                      onTap: () => unawaited(repo.scanMachine(target.machineId)),
                    )
                  : null,
            ),
          )
        else
          LayoutBuilder(
            builder: (ctx, constraints) {
              final w = constraints.maxWidth;
              final cols = w >= 1020 ? 3 : (w >= 660 ? 2 : 1);
              const spacing = 12.0;
              final cardW = (w - spacing * (cols - 1)) / cols;
              return Wrap(
                spacing: spacing,
                runSpacing: spacing,
                children: [
                  for (final cl in clients)
                    SizedBox(
                      width: cardW,
                      child: _AgentSkillDirectoryCard(
                        client: cl,
                        overrideMode:
                            state.settings.agentDeployModes[cl.clientId] ??
                                kSkillDeployModeAuto,
                        desktopEdit: desktopEdit,
                        onChangeDeployMode: (mode) => unawaited(
                          repo.setAgentDeployMode(cl.clientId, mode),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        const SizedBox(height: 14),
        DashboardCard(
          title: '自定义代理技能目录',
          subtitle: '声明式扩展企业内部或小众编码代理的全局/项目技能目录',
          trailing: desktopEdit
              ? McpSoftActionButton(
                  label: '添加自定义目录',
                  icon: Icons.add_rounded,
                  compact: true,
                  onTap: () => unawaited(_openCustomClientDialog(context)),
                )
              : null,
          child: customClients.isEmpty
              ? Text(
                  '尚未配置自定义代理技能目录。',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                )
              : Column(
                  children: [
                    for (var i = 0; i < customClients.length; i++) ...[
                      if (i > 0) Divider(height: 1, color: c.divider),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        customClients[i].displayName,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      SkillDeployModePill(
                                        mode: customClients[i].deployMode,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    customClients[i].globalPath.isNotEmpty
                                        ? customClients[i].globalPath
                                        : customClients[i].projectPath,
                                    style: qingyaMonoStyle(
                                      size: 11.5,
                                      color: c.textTertiary,
                                      tabular: false,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (desktopEdit) ...[
                              IconButton(
                                tooltip: '编辑目录',
                                visualDensity: VisualDensity.compact,
                                onPressed: () => unawaited(
                                  _openCustomClientDialog(
                                    context,
                                    existing: customClients[i],
                                  ),
                                ),
                                icon: Icon(
                                  Icons.edit_outlined,
                                  size: 16,
                                  color: c.textSecondary,
                                ),
                              ),
                              IconButton(
                                tooltip: '删除目录',
                                visualDensity: VisualDensity.compact,
                                onPressed: () => unawaited(
                                  repo.deleteCustomClient(customClients[i].id),
                                ),
                                icon: Icon(
                                  Icons.delete_outline_rounded,
                                  size: 16,
                                  color: c.confirm,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

class _AgentSkillDirectoryCard extends StatelessWidget {
  const _AgentSkillDirectoryCard({
    required this.client,
    required this.overrideMode,
    required this.desktopEdit,
    required this.onChangeDeployMode,
  });

  final SkillClientStatus client;
  final String overrideMode;
  final bool desktopEdit;
  final ValueChanged<String> onChangeDeployMode;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return DashboardCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              AgentIcon(
                agent: skillClientAgentSlug(client.clientId),
                size: 20,
                framed: true,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  client.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              SkillEnvironmentPill(
                environment: client.environment,
                accountLabel: client.accountLabel,
              ),
            ],
          ),
          const SizedBox(height: 8),
          InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.xs),
            onTap: client.skillsDir.isEmpty
                ? null
                : () => copySkillText(context, '技能目录路径', client.skillsDir),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: c.surfaceSubtle.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(QingyaRadius.xs),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      client.skillsDir.isNotEmpty
                          ? client.skillsDir
                          : '未检测到目录',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: qingyaMonoStyle(
                        size: 11,
                        color: c.textSecondary,
                        tabular: false,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.copy_rounded, size: 12, color: c.textTertiary),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              McpTagPill(
                label: '受管 ${client.managedCount}',
                color: c.primary,
                background: c.primarySoft,
              ),
              McpTagPill(
                label: '未纳管 ${client.unmanagedCount}',
                color: client.unmanagedCount > 0 ? c.working : c.textSecondary,
                background: client.unmanagedCount > 0
                    ? c.workingSoft
                    : c.surfaceSubtle,
              ),
              if (client.conflictCount > 0)
                McpTagPill(
                  label: '冲突 ${client.conflictCount}',
                  color: c.confirm,
                  background: c.confirmSoft,
                ),
              if (client.crossBoundary)
                McpTagPill(
                  label: '跨界强制副本',
                  color: c.working,
                  background: c.workingSoft,
                )
              else
                SkillDeployModePill(mode: client.effectiveDeployMode),
            ],
          ),
          if (client.sharedWithClients.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '与 ${client.sharedWithClients.map(skillClientDisplayName).join('、')} 共享同一物理目录',
              style: TextStyle(fontSize: 11.5, color: c.primary),
            ),
          ],
          if (client.notes.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              client.notes,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: c.textTertiary,
              ),
            ),
          ],
          if (desktopEdit && !client.crossBoundary) ...[
            const SizedBox(height: 10),
            SegmentedToggle<String>(
              compact: true,
              value: overrideMode,
              options: const [
                (kSkillDeployModeAuto, '自适应'),
                (kSkillDeployModeSymlink, '软链'),
                (kSkillDeployModeCopy, '副本'),
              ],
              onChanged: onChangeDeployMode,
            ),
          ],
        ],
      ),
    );
  }
}

/// 滚动快照查看与回滚抽屉（每台设备保留最近 10 份，回滚前自动生成 pre_restore 快照）。
Future<void> showSkillSnapshotsSheet(
  BuildContext context,
  WidgetRef ref, {
  required String machineId,
  required String machineName,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 620,
    mobileHeightFactor: 0.85,
    expandMobileHeight: true,
    builder: (_) => _SkillSnapshotsSheetBody(
      machineId: machineId,
      machineName: machineName,
    ),
  );
}

class _SkillSnapshotsSheetBody extends ConsumerStatefulWidget {
  const _SkillSnapshotsSheetBody({
    required this.machineId,
    required this.machineName,
  });

  final String machineId;
  final String machineName;

  @override
  ConsumerState<_SkillSnapshotsSheetBody> createState() =>
      _SkillSnapshotsSheetBodyState();
}

class _SkillSnapshotsSheetBodyState
    extends ConsumerState<_SkillSnapshotsSheetBody> {
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refresh());
    });
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    await ref
        .read(skillRepositoryProvider.notifier)
        .loadSnapshots(widget.machineId);
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _restore(SkillSnapshotMeta snap) async {
    final confirmed = await showMcpConfirmDialog(
      context,
      title: '回滚技能目录快照',
      message:
          '确定将 ${snap.targetPath} 恢复至快照 ${snap.id} 吗？系统将在回滚前自动保留一份当前状态保护快照。',
      confirmLabel: '确认回滚',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    final res = await ref
        .read(skillRepositoryProvider.notifier)
        .restoreSnapshot(widget.machineId, snapshot: snap);
    if (!mounted || res == null) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            res.ok ? '已成功回滚至快照 ${snap.id}' : '回滚失败：${res.error}',
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isSkillDesktopEditMode(context);
    final items = ref.watch(
          skillRepositoryProvider.select((s) => s.snapshots[widget.machineId]),
        ) ??
        const <SkillSnapshotMeta>[];

    return Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 16, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '技能目录滚动快照 · ${widget.machineName}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '每台设备保留最近 10 份目录快照，支持随时无损回滚。',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '刷新快照',
                  onPressed: _loading ? null : () => unawaited(_refresh()),
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 18,
                    color: c.textSecondary,
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : items.isEmpty
                    ? Center(
                        child: Text(
                          '该设备暂无历史技能快照。',
                          style: TextStyle(fontSize: 13, color: c.textTertiary),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                        itemCount: items.length,
                        separatorBuilder: (_, __) =>
                            Divider(height: 1, color: c.divider),
                        itemBuilder: (_, idx) {
                          final snap = items[idx];
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        children: [
                                          Text(
                                            snap.skillSlug,
                                            style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w600,
                                              color: c.textPrimary,
                                            ),
                                          ),
                                          McpTagPill(
                                            label:
                                                skillSnapshotKindLabel(snap.kind),
                                            color: c.textSecondary,
                                            background: c.surfaceSubtle,
                                          ),
                                          if (snap.matchesCurrent)
                                            McpTagPill(
                                              label: '与当前一致',
                                              color: c.done,
                                              background: c.doneSoft,
                                            ),
                                        ],
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        snap.targetPath,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: qingyaMonoStyle(
                                          size: 11.5,
                                          color: c.textTertiary,
                                          tabular: false,
                                        ),
                                      ),
                                      Text(
                                        '${snap.fileCount} 文件 · ${formatSkillBytes(snap.totalBytes)} · ${snap.id}',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: c.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (desktopEdit) ...[
                                  const SizedBox(width: 8),
                                  McpSoftActionButton(
                                    label: '回滚',
                                    icon: Icons.restore_rounded,
                                    compact: true,
                                    onTap: snap.matchesCurrent
                                        ? null
                                        : () => unawaited(_restore(snap)),
                                  ),
                                ],
                              ],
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

class _CustomSkillClientDialog extends ConsumerStatefulWidget {
  const _CustomSkillClientDialog({this.existing});

  final SkillCustomClientConfig? existing;

  @override
  ConsumerState<_CustomSkillClientDialog> createState() =>
      _CustomSkillClientDialogState();
}

class _CustomSkillClientDialogState
    extends ConsumerState<_CustomSkillClientDialog> {
  late final _idCtrl = TextEditingController(text: widget.existing?.id ?? '');
  late final _nameCtrl =
      TextEditingController(text: widget.existing?.displayName ?? '');
  late final _globalCtrl =
      TextEditingController(text: widget.existing?.globalPath ?? '');
  late final _projectCtrl =
      TextEditingController(text: widget.existing?.projectPath ?? '');
  late String _deployMode =
      widget.existing?.deployMode ?? kSkillDeployModeAuto;

  @override
  void dispose() {
    _idCtrl.dispose();
    _nameCtrl.dispose();
    _globalCtrl.dispose();
    _projectCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final id = _idCtrl.text.trim().toLowerCase();
    final name = _nameCtrl.text.trim();
    if (id.isEmpty || name.isEmpty) return;
    final cfg = SkillCustomClientConfig(
      id: id,
      displayName: name,
      globalPath: _globalCtrl.text.trim(),
      projectPath: _projectCtrl.text.trim(),
      deployMode: _deployMode,
      enabled: true,
    );
    final ok = await ref
        .read(skillRepositoryProvider.notifier)
        .upsertCustomClient(cfg);
    if (mounted && ok) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.existing == null ? '添加自定义代理目录' : '编辑自定义代理目录',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _idCtrl,
                    enabled: widget.existing == null,
                    decoration: const InputDecoration(
                      labelText: '代理标识 ID',
                      hintText: '如：my-internal-agent',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _nameCtrl,
                    decoration: const InputDecoration(
                      labelText: '显示名称',
                      hintText: '内部 Agent',
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _globalCtrl,
              decoration: const InputDecoration(
                labelText: '全局技能目录路径',
                hintText: '~/.my-agent/skills',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _projectCtrl,
              decoration: const InputDecoration(
                labelText: '项目级技能相对路径（可选）',
                hintText: '.my-agent/skills',
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  '分发模式：',
                  style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                ),
                const SizedBox(width: 8),
                SegmentedToggle<String>(
                  compact: true,
                  value: _deployMode,
                  options: const [
                    (kSkillDeployModeAuto, '自适应'),
                    (kSkillDeployModeSymlink, '软链'),
                    (kSkillDeployModeCopy, '副本'),
                  ],
                  onChanged: (v) => setState(() => _deployMode = v),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                McpSoftActionButton(
                  label: '取消',
                  compact: true,
                  onTap: () => Navigator.of(context).pop(false),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '保存',
                  primary: true,
                  compact: true,
                  onTap: () => unawaited(_save()),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
