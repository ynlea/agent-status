import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/desktop_only_hint_card.dart';
import '../common/glass_surface.dart';
import '../common/local_path_picker.dart';
import '../common/qingya_form_widgets.dart';
import '../empty_state.dart';
import '../mcp/mcp_common_widgets.dart';
import 'skill_common_widgets.dart';

/// 弹出「添加编码代理」扫描抽屉：先扫描设备真实安装的代理，由用户点击添加后才接管其技能目录。
Future<bool?> showAddSkillAgentSheet(
  BuildContext context, {
  required String machineId,
  required String machineName,
}) {
  return showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 620,
    mobileHeightFactor: 0.85,
    expandMobileHeight: true,
    builder: (_) => _AddSkillAgentSheetBody(
      machineId: machineId,
      machineName: machineName,
    ),
  );
}

/// 同一编码代理下的目录聚合模型（一个代理在页面上仅呈现一张卡片，内部折叠列举多个目录）。
class _AgentDirectoryGroup {
  const _AgentDirectoryGroup({
    required this.clientId,
    required this.displayName,
    required this.targets,
  });

  final String clientId;
  final String displayName;
  final List<SkillClientStatus> targets;

  int get totalManaged =>
      targets.fold<int>(0, (sum, t) => sum + t.managedCount);

  int get totalUnmanaged =>
      targets.fold<int>(0, (sum, t) => sum + t.unmanagedCount);

  int get totalConflicts =>
      targets.fold<int>(0, (sum, t) => sum + t.conflictCount);

  bool get allCrossBoundary =>
      targets.isNotEmpty && targets.every((t) => t.crossBoundary);

  bool get hasCrossBoundary => targets.any((t) => t.crossBoundary);

  String get effectiveDeployMode {
    for (final t in targets) {
      if (!t.crossBoundary && t.effectiveDeployMode.isNotEmpty) {
        return t.effectiveDeployMode;
      }
    }
    return targets.isNotEmpty
        ? targets.first.effectiveDeployMode
        : kSkillDeployModeAuto;
  }

  String get combinedHint {
    final parts = <String>[];
    for (final t in targets) {
      final n = t.notes.trim();
      if (n.isNotEmpty && !parts.contains(n)) {
        parts.add(n);
      }
      final r = t.reloadHint.trim();
      if (r.isNotEmpty && !parts.contains(r)) {
        parts.add('生效方式：$r');
      }
    }
    return parts.join('\n');
  }
}

List<_AgentDirectoryGroup> _groupAgentTargets(
  List<SkillClientStatus> targets, {
  List<String> managedClientIds = const [],
  List<SkillClientStatus> fallbackProbe = const [],
}) {
  final byClient = <String, List<SkillClientStatus>>{};
  for (final t in targets) {
    final cid = t.clientId.trim().toLowerCase();
    if (cid.isEmpty || cid == 'universal') continue;
    final list = byClient.putIfAbsent(cid, () => <SkillClientStatus>[]);
    final dup = list.any(
      (e) =>
          e.skillsDir == t.skillsDir &&
          e.targetKey == t.targetKey &&
          e.environment == t.environment,
    );
    if (!dup) {
      list.add(t);
    }
  }

  // 用户刚点击「添加代理」但监测端尚未完成下一轮状态上报时，立即用探测结果或占位项呈现，避免界面空白。
  for (final rawCid in managedClientIds) {
    final cid = rawCid.trim().toLowerCase();
    if (cid.isEmpty || cid == 'universal' || byClient.containsKey(cid)) {
      continue;
    }
    final probed = fallbackProbe
        .where((e) => e.clientId.trim().toLowerCase() == cid)
        .toList();
    if (probed.isNotEmpty) {
      byClient[cid] = probed;
    } else {
      byClient[cid] = [
        SkillClientStatus(
          clientId: cid,
          displayName: skillClientDisplayName(cid),
          managed: true,
          installed: true,
          skillsDir: '等待设备同步目录状态...',
        ),
      ];
    }
  }

  final groups = <_AgentDirectoryGroup>[];
  byClient.forEach((cid, list) {
    list.sort((a, b) {
      if (a.environment != b.environment) {
        if (a.environment == kSkillClientEnvNative) return -1;
        if (b.environment == kSkillClientEnvNative) return 1;
      }
      return a.skillsDir.compareTo(b.skillsDir);
    });
    final name = list.first.title;
    groups.add(
      _AgentDirectoryGroup(
        clientId: cid,
        displayName: name,
        targets: list,
      ),
    );
  });

  groups.sort(
    (a, b) => a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
  );
  return groups;
}

/// Tab 3（代理目录）：仅展示用户主动添加并接管的编码代理，按代理聚合为等高响应式卡片网格；
/// 通用共享目录（~/.agents/skills）单独收敛为可选开关区域，自定义目录与快照回滚清晰分区。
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
    required String machineId,
  }) async {
    await showQingyaAdaptiveSheet<bool>(
      context: context,
      desktopMaxWidth: 500,
      builder: (_) => _CustomSkillClientDialog(
        existing: existing,
        machineId: machineId,
      ),
    );
  }

  Future<void> _confirmReleaseAgent(
    BuildContext context,
    WidgetRef ref, {
    required String machineId,
    required _AgentDirectoryGroup group,
  }) async {
    final confirmed = await showMcpConfirmDialog(
      context,
      title: '取消接管 ${group.displayName}',
      message:
          '取消接管后，轻芽将停止同步 ${group.displayName}，并清理轻芽投放的软链和受管副本（清理前会自动生成快照，未纳管的本地目录不受影响）。',
      confirmLabel: '确认取消接管',
      danger: true,
    );
    if (!confirmed || !context.mounted) return;
    final ok = await ref
        .read(skillRepositoryProvider.notifier)
        .removeManagedClient(machineId, group.clientId);
    if (!context.mounted) return;
    if (ok) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('已取消接管 ${group.displayName}，轻芽投放项将在同步后清理')),
        );
    }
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
          subtitle: '请先在设备页配对电脑后再管理编码代理技能目录。',
        ),
      );
    }

    final managedIds = state.settings.managedClientsFor(target.machineId);
    final managedSet = managedIds.toSet();
    final managedTargets = <SkillClientStatus>[
      for (final cl in target.clients)
        if (managedSet.contains(cl.clientId.trim().toLowerCase())) cl,
    ];
    final probe = state.probedAgents[target.machineId];
    final groups = _groupAgentTargets(
      managedTargets,
      managedClientIds: managedIds,
      fallbackProbe: probe?.clients ?? const <SkillClientStatus>[],
    );
    final customClients = state.settings.customClients;
    final universalDir = target.universalDir ?? probe?.universalDir;

    // 若设备监测端版本较旧仍在 Status.clients 中上报未接管代理，汇总数字仅统计已接管代理，避免旧上报数据干扰。
    final allReportedAreManaged = target.clients.every(
      (cl) => managedSet.contains(cl.clientId.trim().toLowerCase()),
    );
    final int displayDeployed;
    final int displayUnmanaged;
    if (allReportedAreManaged) {
      displayDeployed = target.deployedCount;
      displayUnmanaged = target.unmanagedCount;
    } else {
      displayDeployed = managedTargets.fold<int>(
        0,
        (sum, t) => sum + t.managedCount,
      );
      displayUnmanaged = managedTargets.fold<int>(
        0,
        (sum, t) => sum + t.unmanagedCount,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!desktopEdit) ...[
          const QingyaDesktopOnlyHintCard(
            compact: true,
            title: '代理接管、策略调整与回滚请在桌面端操作',
            message: '手机端可查看已接管代理的目录路径与纳管统计。',
          ),
          const SizedBox(height: 12),
        ],
        DashboardCard(
          title: '本机中央受管库',
          subtitle: target.centralStoreDir.isNotEmpty
              ? target.centralStoreDir
              : '~/.qingya/skills/store',
          trailing: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SkillSyncStatePill(syncState: target.syncState),
              if (desktopEdit && target.online)
                McpSoftActionButton(
                  label: '添加代理',
                  icon: Icons.add_rounded,
                  primary: true,
                  compact: true,
                  onTap: () => unawaited(
                    showAddSkillAgentSheet(
                      context,
                      machineId: target.machineId,
                      machineName: target.displayName,
                    ),
                  ),
                ),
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
                label: '已接管代理 ${groups.length}',
                color: c.primary,
                background: c.primarySoft,
              ),
              McpTagPill(
                label: '已纳管 ${target.managedSkillCount}',
                color: c.textPrimary,
                background: c.surfaceSubtle,
              ),
              McpTagPill(
                label: '已投影 $displayDeployed',
                color: c.done,
                background: c.doneSoft,
              ),
              McpTagPill(
                label: '未纳管 $displayUnmanaged',
                color: displayUnmanaged > 0 ? c.working : c.textSecondary,
                background: displayUnmanaged > 0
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
        if (groups.isEmpty)
          DashboardCard(
            child: EmptyState(
              compact: true,
              icon: Icons.add_circle_outline_rounded,
              title: '尚未添加要接管的代理',
              subtitle:
                  '轻芽不会默认接管所有代理。点击「添加代理」扫描本机已安装的编码代理，按需选择并接管其技能目录。',
              action: (desktopEdit && target.online)
                  ? McpSoftActionButton(
                      label: '添加代理',
                      icon: Icons.add_rounded,
                      primary: true,
                      compact: true,
                      onTap: () => unawaited(
                        showAddSkillAgentSheet(
                          context,
                          machineId: target.machineId,
                          machineName: target.displayName,
                        ),
                      ),
                    )
                  : null,
            ),
          )
        else
          _ManagedAgentCardGrid(
            groups: groups,
            agentDeployModes: state.settings.agentDeployModes,
            desktopEdit: desktopEdit,
            onChangeDeployMode: (clientId, mode) => unawaited(
              repo.setAgentDeployMode(clientId, mode),
            ),
            onReleaseAgent: (group) => unawaited(
              _confirmReleaseAgent(
                context,
                ref,
                machineId: target.machineId,
                group: group,
              ),
            ),
          ),
        if (universalDir != null || state.settings.syncUniversalGlobalDir) ...[
          const SizedBox(height: 14),
          _UniversalSharedDirCard(
            universalDir: universalDir,
            enabled: state.settings.syncUniversalGlobalDir,
            desktopEdit: desktopEdit,
            onToggle: (val) => unawaited(
              repo.setSyncUniversalGlobalDir(
                val,
                machineId: target.machineId,
              ),
            ),
          ),
        ],
        const SizedBox(height: 14),
        DashboardCard(
          title: '自定义代理技能目录',
          subtitle: '扩展企业内部或小众编码代理的全局 / 项目技能目录',
          trailing: desktopEdit
              ? McpSoftActionButton(
                  label: '添加自定义目录',
                  icon: Icons.add_rounded,
                  compact: true,
                  onTap: () => unawaited(
                    _openCustomClientDialog(
                      context,
                      machineId: target.machineId,
                    ),
                  ),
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
                                    machineId: target.machineId,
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

/// 等高响应式卡片网格（对齐 McpClientsTab，使用 IntrinsicHeight 消除同行卡片高低错落）。
class _ManagedAgentCardGrid extends StatelessWidget {
  const _ManagedAgentCardGrid({
    required this.groups,
    required this.agentDeployModes,
    required this.desktopEdit,
    required this.onChangeDeployMode,
    required this.onReleaseAgent,
  });

  final List<_AgentDirectoryGroup> groups;
  final Map<String, String> agentDeployModes;
  final bool desktopEdit;
  final void Function(String clientId, String mode) onChangeDeployMode;
  final ValueChanged<_AgentDirectoryGroup> onReleaseAgent;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final w = constraints.maxWidth;
        final cols = w >= 1020 ? 3 : (w >= 660 ? 2 : 1);
        const spacing = 12.0;

        Widget buildCard(_AgentDirectoryGroup g, {required bool stretch}) =>
            _GroupedAgentDirectoryCard(
              group: g,
              overrideMode:
                  agentDeployModes[g.clientId] ?? kSkillDeployModeAuto,
              desktopEdit: desktopEdit,
              stretchHeight: stretch,
              onChangeDeployMode: (mode) =>
                  onChangeDeployMode(g.clientId, mode),
              onRelease: () => onReleaseAgent(g),
            );

        if (cols == 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < groups.length; i++) ...[
                if (i > 0) const SizedBox(height: spacing),
                buildCard(groups[i], stretch: false),
              ],
            ],
          );
        }

        final rowCount = (groups.length + cols - 1) ~/ cols;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var r = 0; r < rowCount; r++) ...[
              if (r > 0) const SizedBox(height: spacing),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var col = 0; col < cols; col++) ...[
                      if (col > 0) const SizedBox(width: spacing),
                      Expanded(
                        child: r * cols + col < groups.length
                            ? buildCard(groups[r * cols + col], stretch: true)
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _GroupedAgentDirectoryCard extends StatelessWidget {
  const _GroupedAgentDirectoryCard({
    required this.group,
    required this.overrideMode,
    required this.desktopEdit,
    required this.stretchHeight,
    required this.onChangeDeployMode,
    required this.onRelease,
  });

  final _AgentDirectoryGroup group;
  final String overrideMode;
  final bool desktopEdit;
  final bool stretchHeight;
  final ValueChanged<String> onChangeDeployMode;
  final VoidCallback onRelease;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final hint = group.combinedHint;

    final topSection = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            AgentIcon(
              agent: skillClientAgentSlug(group.clientId),
              size: 20,
              framed: true,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    group.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                  if (group.targets.length > 1)
                    Text(
                      '${group.targets.length} 个技能目录',
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
                ],
              ),
            ),
            if (hint.isNotEmpty)
              Tooltip(
                message: hint,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.info_outline_rounded,
                    size: 16,
                    color: c.textTertiary,
                  ),
                ),
              ),
            if (desktopEdit)
              IconButton(
                tooltip: '取消接管',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(
                  minWidth: 28,
                  minHeight: 28,
                ),
                onPressed: onRelease,
                icon: Icon(
                  Icons.link_off_rounded,
                  size: 16,
                  color: c.textTertiary,
                ),
              ),
          ],
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            McpTagPill(
              label: '受管 ${group.totalManaged}',
              color: c.primary,
              background: c.primarySoft,
            ),
            McpTagPill(
              label: '未纳管 ${group.totalUnmanaged}',
              color: group.totalUnmanaged > 0 ? c.working : c.textSecondary,
              background: group.totalUnmanaged > 0
                  ? c.workingSoft
                  : c.surfaceSubtle,
            ),
            if (group.totalConflicts > 0)
              McpTagPill(
                label: '冲突 ${group.totalConflicts}',
                color: c.confirm,
                background: c.confirmSoft,
              ),
            if (group.hasCrossBoundary)
              McpTagPill(
                label: '跨界强制副本',
                color: c.working,
                background: c.workingSoft,
              )
            else
              SkillDeployModePill(mode: group.effectiveDeployMode),
          ],
        ),
        const SizedBox(height: 10),
        for (var i = 0; i < group.targets.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          _DirectoryPathTile(
            target: group.targets[i],
            showEnvHeader: group.targets.length > 1 ||
                group.targets[i].environment != kSkillClientEnvNative ||
                group.targets[i].accountLabel.isNotEmpty,
          ),
        ],
      ],
    );

    return DashboardCard(
      padding: const EdgeInsets.all(14),
      expandChild: stretchHeight,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: stretchHeight ? MainAxisSize.max : MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          topSection,
          if (desktopEdit && !group.allCrossBoundary)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: SegmentedToggle<String>(
                compact: true,
                value: overrideMode,
                options: const [
                  (kSkillDeployModeAuto, '自适应'),
                  (kSkillDeployModeSymlink, '软链'),
                  (kSkillDeployModeCopy, '副本'),
                ],
                onChanged: onChangeDeployMode,
              ),
            ),
        ],
      ),
    );
  }
}

class _DirectoryPathTile extends StatelessWidget {
  const _DirectoryPathTile({
    required this.target,
    required this.showEnvHeader,
  });

  final SkillClientStatus target;
  final bool showEnvHeader;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final peers = target.sharedWithClients;
    final peerSummary = peers.isEmpty
        ? ''
        : peers.length <= 3
            ? '与 ${peers.map(skillClientDisplayName).join('、')} 共享'
            : '与 ${peers.take(2).map(skillClientDisplayName).join('、')} 等 ${peers.length} 个代理共享';

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.xs),
      onTap: target.skillsDir.isEmpty
          ? null
          : () => copySkillText(context, '技能目录路径', target.skillsDir),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
        decoration: BoxDecoration(
          color: c.surfaceSubtle.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(QingyaRadius.xs),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showEnvHeader) ...[
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SkillEnvironmentPill(
                    environment: target.environment,
                    accountLabel: target.accountLabel,
                  ),
                  Text(
                    '受管 ${target.managedCount} · 未纳管 ${target.unmanagedCount}',
                    style: TextStyle(fontSize: 10.5, color: c.textTertiary),
                  ),
                ],
              ),
              const SizedBox(height: 4),
            ],
            Row(
              children: [
                Expanded(
                  child: Text(
                    target.skillsDir.isNotEmpty
                        ? target.skillsDir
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
            if (peerSummary.isNotEmpty) ...[
              const SizedBox(height: 3),
              Text(
                peerSummary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10.5, color: c.primary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _UniversalSharedDirCard extends StatelessWidget {
  const _UniversalSharedDirCard({
    required this.universalDir,
    required this.enabled,
    required this.desktopEdit,
    required this.onToggle,
  });

  final SkillClientStatus? universalDir;
  final bool enabled;
  final bool desktopEdit;
  final ValueChanged<bool> onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dirPath = universalDir?.skillsDir.isNotEmpty == true
        ? universalDir!.skillsDir
        : '~/.agents/skills';
    final peers = universalDir?.sharedWithClients ?? const <String>[];
    final peerText = peers.isEmpty
        ? '遵循通用标准的编码代理会共同读取此目录，默认不接管。'
        : '本机已检测到的关联代理：${peers.map(skillClientDisplayName).join('、')}。';

    return DashboardCard(
      title: '通用共享技能目录',
      subtitle: dirPath,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          McpTagPill(
            label: enabled ? '已开启同步' : '未接管',
            color: enabled ? c.done : c.textTertiary,
            background: enabled ? c.doneSoft : c.surfaceSubtle,
          ),
          if (desktopEdit) ...[
            const SizedBox(width: 8),
            Switch.adaptive(
              value: enabled,
              onChanged: onToggle,
            ),
          ],
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (universalDir != null) ...[
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                McpTagPill(
                  label: '受管 ${universalDir!.managedCount}',
                  color: c.primary,
                  background: c.primarySoft,
                ),
                McpTagPill(
                  label: '未纳管 ${universalDir!.unmanagedCount}',
                  color: universalDir!.unmanagedCount > 0
                      ? c.working
                      : c.textSecondary,
                  background: universalDir!.unmanagedCount > 0
                      ? c.workingSoft
                      : c.surfaceSubtle,
                ),
              ],
            ),
            const SizedBox(height: 6),
          ],
          Text(
            peerText,
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ],
      ),
    );
  }
}

class _AddSkillAgentSheetBody extends ConsumerStatefulWidget {
  const _AddSkillAgentSheetBody({
    required this.machineId,
    required this.machineName,
  });

  final String machineId;
  final String machineName;

  @override
  ConsumerState<_AddSkillAgentSheetBody> createState() =>
      _AddSkillAgentSheetBodyState();
}

class _AddSkillAgentSheetBodyState
    extends ConsumerState<_AddSkillAgentSheetBody> {
  bool _scanning = true;
  bool _saving = false;
  String? _error;
  SkillScanResult? _probe;
  final Set<String> _selectedIds = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_runProbe());
    });
  }

  Future<void> _runProbe() async {
    setState(() {
      _scanning = true;
      _error = null;
    });
    final res = await ref
        .read(skillRepositoryProvider.notifier)
        .probeInstalledAgents(widget.machineId);
    if (!mounted) return;
    if (res == null) {
      setState(() {
        _scanning = false;
        _error = ref.read(skillRepositoryProvider).error ?? '未能扫描到本机已安装的代理';
      });
      return;
    }
    setState(() {
      _probe = res;
      _scanning = false;
    });
  }

  Future<void> _confirmAdd() async {
    if (_selectedIds.isEmpty) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final ok = await ref
        .read(skillRepositoryProvider.notifier)
        .addManagedClients(widget.machineId, _selectedIds.toList());
    if (!mounted) return;
    setState(() => _saving = false);
    if (!ok) {
      setState(() {
        _error = ref.read(skillRepositoryProvider).error ?? '保存接管设置失败';
      });
      return;
    }
    Navigator.of(context).pop(true);
  }

  Future<void> _openCustomDir() async {
    final added = await showQingyaAdaptiveSheet<bool>(
      context: context,
      desktopMaxWidth: 500,
      builder: (_) => _CustomSkillClientDialog(machineId: widget.machineId),
    );
    if (added == true && mounted) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final managedIds = ref
        .watch(skillRepositoryProvider.select((s) => s.settings))
        .managedClientsFor(widget.machineId)
        .toSet();
    final detectedClients = <SkillClientStatus>[
      for (final cl in _probe?.clients ?? const <SkillClientStatus>[])
        if (cl.installed || managedIds.contains(cl.clientId.trim().toLowerCase()))
          cl,
    ];
    final groups = _groupAgentTargets(detectedClients);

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
                        '添加编码代理 · ${widget.machineName}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '仅列出本机实际检测到的编码代理，勾选并添加后才会接管其技能目录。',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '重新扫描',
                  onPressed: _scanning ? null : () => unawaited(_runProbe()),
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 18,
                    color: c.textSecondary,
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(false),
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
            child: _scanning
                ? const Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(strokeWidth: 2),
                        SizedBox(height: 12),
                        Text('正在扫描本机已安装的编码代理...'),
                      ],
                    ),
                  )
                : SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_error != null) ...[
                          McpInlineErrorBanner(message: _error!),
                          const SizedBox(height: 12),
                        ],
                        if (groups.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 28),
                            child: Center(
                              child: Text(
                                '未检测到已安装的内置编码代理，可通过左下角添加自定义目录。',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          )
                        else
                          for (final g in groups) ...[
                            _buildCandidateRow(
                              c,
                              g,
                              alreadyManaged: managedIds.contains(g.clientId),
                            ),
                            const SizedBox(height: 8),
                          ],
                      ],
                    ),
                  ),
          ),
          Divider(height: 1, color: c.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
            child: Row(
              children: [
                McpSoftActionButton(
                  label: '自定义目录',
                  icon: Icons.create_new_folder_outlined,
                  compact: true,
                  onTap: _saving ? null : () => unawaited(_openCustomDir()),
                ),
                const Spacer(),
                McpSoftActionButton(
                  label: '取消',
                  compact: true,
                  onTap: _saving ? null : () => Navigator.of(context).pop(false),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '添加并接管 (${_selectedIds.length})',
                  icon: Icons.check_rounded,
                  primary: true,
                  loading: _saving,
                  compact: true,
                  onTap: (_saving || _selectedIds.isEmpty)
                      ? null
                      : () => unawaited(_confirmAdd()),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCandidateRow(
    QingyaPalette c,
    _AgentDirectoryGroup group, {
    required bool alreadyManaged,
  }) {
    final selected = alreadyManaged || _selectedIds.contains(group.clientId);
    final totalSkills = group.totalManaged + group.totalUnmanaged;
    final pathSummary = group.targets.length == 1
        ? group.targets.first.skillsDir
        : '${group.targets.first.skillsDir} 等 ${group.targets.length} 个目录';

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.md),
      onTap: alreadyManaged
          ? null
          : () {
              setState(() {
                if (_selectedIds.contains(group.clientId)) {
                  _selectedIds.remove(group.clientId);
                } else {
                  _selectedIds.add(group.clientId);
                }
              });
            },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: alreadyManaged
              ? c.surfaceSubtle.withValues(alpha: 0.45)
              : (selected ? c.primarySoft.withValues(alpha: 0.35) : c.card),
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(
            color: (!alreadyManaged && selected)
                ? c.primary.withValues(alpha: 0.5)
                : c.hairline,
          ),
        ),
        child: Row(
          children: [
            Checkbox(
              value: selected,
              visualDensity: VisualDensity.compact,
              onChanged: alreadyManaged
                  ? null
                  : (v) {
                      setState(() {
                        if (v == true) {
                          _selectedIds.add(group.clientId);
                        } else {
                          _selectedIds.remove(group.clientId);
                        }
                      });
                    },
            ),
            const SizedBox(width: 4),
            AgentIcon(
              agent: skillClientAgentSlug(group.clientId),
              size: 20,
              framed: true,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    group.displayName,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    pathSummary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: qingyaMonoStyle(
                      size: 11,
                      color: c.textTertiary,
                      tabular: false,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (alreadyManaged)
              McpTagPill(
                label: '已接管',
                color: c.done,
                background: c.doneSoft,
              )
            else
              McpTagPill(
                label: totalSkills > 0 ? '发现 $totalSkills 个技能' : '已安装',
                color: totalSkills > 0 ? c.primary : c.textSecondary,
                background: totalSkills > 0 ? c.primarySoft : c.surfaceSubtle,
              ),
          ],
        ),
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
  String? filterClientId,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 640,
    mobileHeightFactor: 0.85,
    expandMobileHeight: true,
    builder: (_) => _SkillSnapshotsSheetBody(
      machineId: machineId,
      machineName: machineName,
      filterClientId: filterClientId,
    ),
  );
}

class _SkillSnapshotsSheetBody extends StatefulWidget {
  const _SkillSnapshotsSheetBody({
    required this.machineId,
    required this.machineName,
    this.filterClientId,
  });

  final String machineId;
  final String machineName;
  final String? filterClientId;

  @override
  State<_SkillSnapshotsSheetBody> createState() =>
      _SkillSnapshotsSheetBodyState();
}

class _SkillSnapshotsSheetBodyState extends State<_SkillSnapshotsSheetBody> {
  final _listKey = GlobalKey<SkillSnapshotsListViewState>();

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return QingyaModalScaffold(
      title: '技能目录快照 · ${widget.machineName}',
      subtitle: '每台设备保留最近的技能目录备份，支持随时无损恢复',
      scrollable: false,
      showFooter: false,
      bodyPadding: EdgeInsets.zero,
      headerTrailing: IconButton(
        tooltip: '刷新快照',
        visualDensity: VisualDensity.compact,
        onPressed: () => _listKey.currentState?.reload(),
        icon: Icon(Icons.refresh_rounded, size: 18, color: c.textSecondary),
      ),
      child: SkillSnapshotsListView(
        key: _listKey,
        machineId: widget.machineId,
        filterClientId: widget.filterClientId,
      ),
    );
  }
}

/// 可嵌入统一快照弹窗的技能目录快照列表。
class SkillSnapshotsListView extends ConsumerStatefulWidget {
  const SkillSnapshotsListView({
    super.key,
    required this.machineId,
    this.filterClientId,
  });

  final String machineId;
  final String? filterClientId;

  @override
  ConsumerState<SkillSnapshotsListView> createState() =>
      SkillSnapshotsListViewState();
}

class SkillSnapshotsListViewState
    extends ConsumerState<SkillSnapshotsListView> {
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(reload());
    });
  }

  Future<void> reload() async {
    setState(() => _loading = true);
    await ref
        .read(skillRepositoryProvider.notifier)
        .loadSnapshots(widget.machineId);
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _restore(SkillSnapshotMeta snap) async {
    final confirmed = await showMcpConfirmDialog(
      context,
      title: '恢复技能目录快照',
      message:
          '确定将 ${snap.targetPath} 恢复至快照 ${snap.id} 吗？恢复前会自动保留一份当前目录的备份快照。',
      confirmLabel: '确认恢复',
      danger: false,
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
            res.ok ? '已恢复至快照 ${snap.id}' : '恢复失败：${res.error}',
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isSkillDesktopEditMode(context);
    final rawItems = ref.watch(
          skillRepositoryProvider.select((s) => s.snapshots[widget.machineId]),
        ) ??
        const <SkillSnapshotMeta>[];
    final filterNorm = (widget.filterClientId ?? '').trim().toLowerCase();
    final items = filterNorm.isEmpty
        ? rawItems
        : rawItems.where((s) {
            final cid = s.clientId.trim().toLowerCase();
            if (cid.isNotEmpty) return cid == filterNorm;
            return s.targetPath.toLowerCase().contains(filterNorm);
          }).toList();

    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (items.isEmpty) {
      return Center(
        child: Text(
          filterNorm.isEmpty ? '当前设备暂无技能目录快照' : '该代理暂无技能目录快照',
          style: TextStyle(fontSize: 13, color: c.textTertiary),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      itemCount: items.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (_, idx) {
        final snap = items[idx];
        return Container(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.42 : 0.58),
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(color: c.hairline),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AgentIcon(
                agent: snap.clientId.isNotEmpty
                    ? skillClientAgentSlug(snap.clientId)
                    : 'universal',
                size: 16,
                framed: true,
                frameSize: 32,
                borderRadius: QingyaRadius.sm,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          snap.skillSlug,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        if (snap.clientId.isNotEmpty)
                          McpTagPill(
                            label: skillClientDisplayName(snap.clientId),
                            color: c.textSecondary,
                            background: c.card,
                          ),
                        McpTagPill(
                          label: skillSnapshotKindLabel(snap.kind),
                          color: c.textSecondary,
                          background: c.card,
                        ),
                        if (snap.matchesCurrent)
                          McpTagPill(
                            label: '与当前一致',
                            color: c.done,
                            background: c.doneSoft,
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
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
                    const SizedBox(height: 3),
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
                const SizedBox(width: 10),
                McpSoftActionButton(
                  label: '恢复快照',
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
    );
  }
}

/// 弹出新增或编辑自定义代理技能目录对话框。
Future<bool?> showCustomSkillClientDialog(
  BuildContext context, {
  SkillCustomClientConfig? existing,
  String machineId = '',
  List<String> seedVisibleIds = const [],
}) {
  return showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 520,
    builder: (_) => _CustomSkillClientDialog(
      existing: existing,
      machineId: machineId,
      seedVisibleIds: seedVisibleIds,
    ),
  );
}

class _CustomSkillClientDialog extends ConsumerStatefulWidget {
  const _CustomSkillClientDialog({
    this.existing,
    this.machineId = '',
    this.seedVisibleIds = const [],
  });

  final SkillCustomClientConfig? existing;
  final String machineId;
  final List<String> seedVisibleIds;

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
  bool _enableSkill = true;
  bool _idTouched = false;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _idCtrl.dispose();
    _nameCtrl.dispose();
    _globalCtrl.dispose();
    _projectCtrl.dispose();
    super.dispose();
  }

  String _deriveSlug(String input) {
    final cleaned = input
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
        .replaceAll(RegExp(r'-{2,}'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return cleaned;
  }

  void _onNameChanged(String value) {
    if (widget.existing == null && !_idTouched) {
      final slug = _deriveSlug(value);
      if (slug.isNotEmpty) {
        _idCtrl.text = slug;
      }
    }
    if (_error != null) setState(() => _error = null);
  }

  Future<void> _pickGlobalDir() async {
    final picked = await pickLocalDirectory(dialogTitle: '选择自定义代理全局技能目录');
    if (!mounted || picked == null || picked.isEmpty) return;
    setState(() {
      _globalCtrl.text = picked;
      _error = null;
      if (_nameCtrl.text.trim().isEmpty) {
        final normalized = picked.replaceAll(r'\', '/');
        final parts =
            normalized.split('/').where((s) => s.trim().isNotEmpty).toList();
        var candidate = parts.isNotEmpty ? parts.last : '';
        if (candidate.toLowerCase() == 'skills' && parts.length >= 2) {
          candidate = parts[parts.length - 2];
        }
        candidate = candidate.replaceFirst(RegExp(r'^\.+'), '');
        if (candidate.isNotEmpty) {
          _nameCtrl.text = candidate;
          if (widget.existing == null && !_idTouched) {
            final slug = _deriveSlug(candidate);
            if (slug.isNotEmpty) _idCtrl.text = slug;
          }
        }
      }
    });
  }

  Future<void> _save() async {
    final name = _nameCtrl.text.trim();
    var id = _idCtrl.text.trim().toLowerCase();
    if (id.isEmpty && name.isNotEmpty) {
      id = _deriveSlug(name);
      if (id.isEmpty) {
        id = 'custom-${DateTime.now().millisecondsSinceEpoch % 100000}';
      }
      _idCtrl.text = id;
    }
    final globalPath = _globalCtrl.text.trim();
    final projectPath = _projectCtrl.text.trim();

    if (name.isEmpty) {
      setState(() => _error = '请填写代理显示名称');
      return;
    }
    if (id.isEmpty) {
      setState(() => _error = '请填写英文或数字组成的代理标识');
      return;
    }
    if (globalPath.isEmpty && projectPath.isEmpty) {
      setState(() => _error = '请至少填写全局技能目录路径或项目级技能相对路径');
      return;
    }

    setState(() {
      _saving = true;
      _error = null;
    });
    final cfg = SkillCustomClientConfig(
      id: id,
      displayName: name,
      globalPath: globalPath,
      projectPath: projectPath,
      deployMode: _deployMode,
      enabled: true,
    );
    final ok = await ref
        .read(skillRepositoryProvider.notifier)
        .upsertCustomClient(
          cfg,
          machineId: widget.machineId,
          enableSkill: widget.existing != null || _enableSkill,
          seedVisibleIds: widget.seedVisibleIds,
        );
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _saving = false;
        _error = ref.read(skillRepositoryProvider).error ?? '保存自定义代理失败';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(activeConnectionProvider);
    final canBrowse = canBrowseLocalMachinePaths(
      connection: conn,
      machineId: widget.machineId,
    );

    return QingyaModalScaffold(
      title: widget.existing == null ? '添加自定义代理' : '编辑自定义代理',
      subtitle: '配置自定义技能目录后，会与内置编码代理一样展示在代理工作区中统一管理',
      errorText: _error,
      confirmLabel: widget.existing == null ? '添加代理' : '保存修改',
      confirmLoading: _saving,
      onConfirm: _saving ? null : () => unawaited(_save()),
      footerLeading: widget.existing == null
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  height: 26,
                  child: Transform.scale(
                    scale: 0.82,
                    alignment: Alignment.centerLeft,
                    child: Switch.adaptive(
                      value: _enableSkill,
                      onChanged: (v) => setState(() => _enableSkill = v),
                    ),
                  ),
                ),
                Text(
                  _enableSkill ? '添加后开启技能同步' : '仅添加卡片',
                  style: TextStyle(
                    fontSize: 12,
                    color: context.qingya.textSecondary,
                  ),
                ),
              ],
            )
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          QingyaFormField(
            label: '全局技能目录路径',
            controller: _globalCtrl,
            hintText: '如 ~/.my-agent/skills',
            monospace: true,
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            trailingButton: canBrowse
                ? McpSoftActionButton(
                    label: '浏览…',
                    icon: Icons.folder_open_rounded,
                    compact: true,
                    onTap: () => unawaited(_pickGlobalDir()),
                  )
                : null,
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: QingyaFormField(
                  label: '显示名称',
                  controller: _nameCtrl,
                  hintText: '如 内部编程助手',
                  onChanged: _onNameChanged,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: QingyaFormField(
                  label: '代理标识',
                  trailingHint: widget.existing == null ? '自动生成可改' : '不可修改',
                  controller: _idCtrl,
                  enabled: widget.existing == null,
                  hintText: '如 my-agent',
                  monospace: true,
                  onChanged: (_) {
                    _idTouched = true;
                    if (_error != null) setState(() => _error = null);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          QingyaFormField(
            label: '项目级技能相对路径',
            trailingHint: '选填，在项目目录下生效',
            controller: _projectCtrl,
            hintText: '如 .my-agent/skills',
            monospace: true,
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
          ),
          const SizedBox(height: 14),
          QingyaOptionPills<String>(
            label: '技能分发方式',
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
    );
  }
}
