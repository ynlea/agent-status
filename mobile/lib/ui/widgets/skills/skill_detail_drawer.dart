import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/desktop_only_hint_card.dart';
import '../common/glass_surface.dart';
import '../common/qingya_markdown_view.dart';
import '../mcp/mcp_common_widgets.dart';
import '../workspace/workspace_navigation.dart';
import 'skill_common_widgets.dart';

/// 双端统一的技能详情容器：
/// - 桌面宽屏（>=720）：右侧滑出 680px 通透抽屉，支持 `QingyaDrawerStack` 同抽屉下钻只读审查脚本/参考文件
/// - 手机窄屏（<720）：圆角实底 90% 底部抽屉
Future<void> showSkillDetailPanel(
  BuildContext context, {
  required SkillRecord skill,
  required String machineId,
  int initialTab = 0,
}) {
  final child = SkillDetailDrawer(
    skillId: skill.id,
    initialSkill: skill,
    machineId: machineId,
    initialTab: initialTab,
  );
  if (isWideLayout(context)) {
    return showQingyaDetailDrawer<void>(
      context,
      title: skill.displayName,
      width: 680,
      child: child,
    );
  }
  return showQingyaAdaptiveSheet<void>(
    context: context,
    mobileHeightFactor: 0.90,
    expandMobileHeight: true,
    builder: (_) => child,
  );
}

class SkillDetailDrawer extends ConsumerStatefulWidget {
  const SkillDetailDrawer({
    super.key,
    required this.skillId,
    required this.initialSkill,
    required this.machineId,
    this.initialTab = 0,
  });

  final String skillId;
  final SkillRecord initialSkill;
  final String machineId;
  final int initialTab;

  @override
  ConsumerState<SkillDetailDrawer> createState() => _SkillDetailDrawerState();
}

class _SkillDetailDrawerState extends ConsumerState<SkillDetailDrawer> {
  late int _tab = widget.initialTab.clamp(0, 2);
  bool _reverseTab = false;
  bool _loadingDoc = false;
  SkillReadFileResult? _docResult;

  SkillRecord _resolveSkill(SkillState state) {
    for (final s in state.skills) {
      if (s.id == widget.skillId) return s;
    }
    return widget.initialSkill;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadSkillMarkdown());
    });
  }

  Future<void> _loadSkillMarkdown({bool force = false}) async {
    final state = ref.read(skillRepositoryProvider);
    final skill = _resolveSkill(state);
    final cached = state.cachedFile(skill.id, 'SKILL.md');
    if (!force && cached != null) {
      if (mounted) setState(() => _docResult = cached);
      return;
    }
    if (mounted) setState(() => _loadingDoc = true);
    final res = await ref.read(skillRepositoryProvider.notifier).readSkillFile(
          machineId: widget.machineId,
          skill: skill,
          relativePath: 'SKILL.md',
          forceRefresh: force,
        );
    if (!mounted) return;
    setState(() {
      _docResult = res;
      _loadingDoc = false;
    });
  }

  Future<void> _openFileViewer(SkillRecord skill, SkillFileEntry entry) async {
    final viewer = SkillFileReadOnlyPanel(
      machineId: widget.machineId,
      skill: skill,
      file: entry,
    );
    if (QingyaDrawerStack.maybeOf(context) != null || isWideLayout(context)) {
      await showQingyaDetailDrawer<void>(
        context,
        title: entry.path,
        width: 680,
        child: viewer,
      );
      return;
    }
    await showQingyaAdaptiveSheet<void>(
      context: context,
      mobileHeightFactor: 0.88,
      expandMobileHeight: true,
      builder: (_) => viewer,
    );
  }

  Future<void> _confirmDelete(SkillRecord skill) async {
    final ok = await showMcpConfirmDialog(
      context,
      title: '删除托管技能',
      message:
          '确定从中心库删除「${skill.displayName}」吗？各设备在下次同步时将移除受管投影并保留备份快照。',
      confirmLabel: '确认删除',
      danger: true,
    );
    if (!ok || !mounted) return;
    final deleted =
        await ref.read(skillRepositoryProvider.notifier).deleteSkill(skill.id);
    if (!mounted || !deleted) return;
    final stack = QingyaDrawerStack.maybeOf(context);
    if (stack != null) {
      stack.closeAll();
    } else {
      Navigator.of(context).pop();
    }
  }

  Future<void> _resolveConflict(
    SkillConflict conflict,
    String action,
  ) async {
    if (action == kSkillConflictActionSnapshotAndOverwrite) {
      final confirmed = await showMcpConfirmDialog(
        context,
        title: '备份快照后以中心库覆盖',
        message: '将先对 ${conflict.targetPath} 创建滚动快照，再以中心库版本覆盖本地修改。确定继续？',
        confirmLabel: '备份并覆盖',
        danger: true,
      );
      if (!confirmed || !mounted) return;
    }
    final targetMid = conflict.machineId.isNotEmpty
        ? conflict.machineId
        : widget.machineId;
    final res = await ref
        .read(skillRepositoryProvider.notifier)
        .resolveConflict(
          machineId: targetMid,
          conflict: conflict,
          action: action,
        );
    if (!mounted || res == null) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            res.ok
                ? '已执行「${skillConflictActionLabel(action)}」'
                : '冲突处理失败：${res.error}',
          ),
        ),
      );
  }

  Future<void> _changeSkillScope(
    SkillRecord skill,
    String nextScope,
    SkillMachineStatus? activeMachine,
    List<SkillMachineStatus> machines,
  ) async {
    if (skill.scope == nextScope) return;
    final repo = ref.read(skillRepositoryProvider.notifier);
    if (nextScope == kSkillScopeGlobal) {
      await repo.updateSkillRecord(
        skill.copyWith(scope: kSkillScopeGlobal, machineId: '', projectId: ''),
      );
      return;
    }
    if (nextScope == kSkillScopeDeviceLocal) {
      var targetMid = skill.machineId.isNotEmpty
          ? skill.machineId
          : (activeMachine?.machineId ?? '');
      if (targetMid.isEmpty && machines.isNotEmpty) {
        targetMid = machines.first.machineId;
      }
      if (machines.length > 1) {
        final picked = await _pickScopeMachine(machines, targetMid);
        if (!mounted || picked == null || picked.isEmpty) return;
        targetMid = picked;
      }
      if (targetMid.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.maybeOf(context)
            ?..hideCurrentSnackBar()
            ..showSnackBar(
              const SnackBar(content: Text('切换为「仅本机」前请先绑定目标设备')),
            );
        }
        return;
      }
      await repo.updateSkillRecord(
        skill.copyWith(
          scope: kSkillScopeDeviceLocal,
          machineId: targetMid,
          projectId: '',
        ),
      );
      return;
    }
    if (nextScope == kSkillScopeProject) {
      final pickedProject = await _pickScopeProject(skill.projectId);
      if (!mounted || pickedProject == null || pickedProject.trim().isEmpty) {
        return;
      }
      await repo.updateSkillRecord(
        skill.copyWith(
          scope: kSkillScopeProject,
          machineId: '',
          projectId: pickedProject.trim(),
        ),
      );
    }
  }

  Future<String?> _pickScopeMachine(
    List<SkillMachineStatus> machines,
    String initialId,
  ) {
    return showQingyaAdaptiveSheet<String>(
      context: context,
      desktopMaxWidth: 420,
      builder: (ctx) {
        final c = ctx.qingya;
        return Material(
          type: MaterialType.transparency,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '选择绑定的目标设备',
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 10),
                for (final m in machines)
                  InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    onTap: () => Navigator.of(ctx).pop(m.machineId),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          McpStatusDot(
                            color: m.online ? c.done : c.offline,
                            size: 7,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              m.displayName,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          if (m.machineId == initialId)
                            Icon(
                              Icons.check_rounded,
                              size: 16,
                              color: c.primary,
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<String?> _pickScopeProject(String initialProjectId) {
    final projects =
        ref.read(mcpGatewayRepositoryProvider).config?.projects ?? const [];
    return showQingyaAdaptiveSheet<String>(
      context: context,
      desktopMaxWidth: 440,
      builder: (_) => _ScopeProjectPickerSheet(
        initialProjectId: initialProjectId,
        projectOptions: [
          for (final p in projects)
            (p.id, p.name.isNotEmpty ? '${p.name} (${p.id})' : p.id),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final state = ref.watch(skillRepositoryProvider);
    ref.watch(
      statusRepositoryProvider.select((s) => s.machinesWorkspaceSignature),
    );
    final conn = ref.watch(activeConnectionProvider);
    final statusSnap = ref.read(statusRepositoryProvider);
    final statusMachines = statusSnap.machines;
    final skill = _resolveSkill(state);
    final desktopEdit = isSkillDesktopEditMode(context);
    final inDrawer = QingyaDrawerStack.maybeOf(context) != null;
    final machines = collectKnownSkillMachines(
      state,
      statusMachines,
      restrictToStatusMachines:
          !conn.demoMode && statusSnap.authoritativeMachineIds != null,
      filterByStatusMachines: !conn.demoMode,
    );
    final activeMachine = state.statusFor(widget.machineId) ??
        machines.where((m) => m.machineId == widget.machineId).firstOrNull ??
        machines.firstOrNull;
    final conflicts = state.conflictsForSkill(skill);

    return Material(
      color: Colors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(20, inDrawer ? 8 : 14, 20, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!inDrawer) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          skill.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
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
                  const SizedBox(height: 6),
                ],
                // 精简头部：与代理详情抽屉保持一致（图标 + 名称 + 一行元数据，减少标签堆砌）
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      ),
                      child: Icon(
                        Icons.auto_awesome_rounded,
                        size: 17,
                        color: skill.audit.isHighRisk ? c.confirm : c.primary,
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            skill.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            [
                              skill.slug,
                              skillSourceKindLabel(
                                skill.origin.kind,
                                marketName: skill.origin.marketName,
                              ),
                              if (skill.updateAvailable) '有可用更新',
                              if (conflicts.isNotEmpty) '${conflicts.length} 冲突',
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: conflicts.isNotEmpty
                                  ? c.confirm
                                  : c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (skill.audit.isHighRisk) ...[
                      const SizedBox(width: 8),
                      SkillAuditBadge(audit: skill.audit),
                    ],
                  ],
                ),
                if (skill.description.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    skill.description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.45,
                      color: c.textSecondary,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: SegmentedToggle<int>(
                          compact: true,
                          value: _tab,
                          options: [
                            const (0, '说明文档'),
                            (
                              1,
                              conflicts.isNotEmpty
                                  ? '代理与分发 (${conflicts.length})'
                                  : '代理与分发',
                            ),
                            (2, '文件清单 (${skill.files.length})'),
                          ],
                          onChanged: (v) => setState(() {
                            _reverseTab = v < _tab;
                            _tab = v;
                          }),
                        ),
                      ),
                    ),
                    if (desktopEdit) ...[
                      const SizedBox(width: 8),
                      McpSoftActionButton(
                        label: '删除',
                        icon: Icons.delete_outline_rounded,
                        danger: true,
                        compact: true,
                        onTap: () => unawaited(_confirmDelete(skill)),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
              child: QingyaSharedAxisSwitcher(
                reverse: _reverseTab,
                child: KeyedSubtree(
                  key: ValueKey('skill-detail-tab-$_tab'),
                  child: switch (_tab) {
                    0 => _buildDocumentTab(context, c, skill),
                    1 => _buildDistributionTab(
                        context,
                        c,
                        state,
                        skill,
                        activeMachine,
                        machines,
                        conflicts,
                        desktopEdit,
                      ),
                    _ => _buildFilesTab(context, c, skill),
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDocumentTab(
    BuildContext context,
    QingyaPalette c,
    SkillRecord skill,
  ) {
    final doc = _docResult ??
        ref.read(skillRepositoryProvider).cachedFile(skill.id, 'SKILL.md');
    final md = (doc?.ok == true && doc!.content.trim().isNotEmpty)
        ? doc.content
        : '# ${skill.displayName}\n\n${skill.description}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (skill.audit.hasFindings) ...[
          _AuditFindingsCard(audit: skill.audit),
          const SizedBox(height: 14),
        ],
        DashboardCard(
          title: 'SKILL.md',
          subtitle: doc?.truncated == true ? '已按安全限额截断至 48 KiB' : null,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: '刷新文档',
                visualDensity: VisualDensity.compact,
                onPressed: _loadingDoc
                    ? null
                    : () => unawaited(_loadSkillMarkdown(force: true)),
                icon: Icon(
                  Icons.refresh_rounded,
                  size: 16,
                  color: c.textSecondary,
                ),
              ),
              IconButton(
                tooltip: '复制原文',
                visualDensity: VisualDensity.compact,
                onPressed: () => copySkillText(context, 'SKILL.md 原文', md),
                icon: Icon(
                  Icons.copy_rounded,
                  size: 16,
                  color: c.textSecondary,
                ),
              ),
            ],
          ),
          child: _loadingDoc && doc == null
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                )
              : QingyaMarkdownView(
                  data: md,
                  selectable: true,
                  showSourceToggle: true,
                  emptyPlaceholder: '暂无 SKILL.md 说明内容',
                ),
        ),
        if (skill.tags.isNotEmpty || skill.origin.shortSummary.isNotEmpty) ...[
          const SizedBox(height: 12),
          DashboardCard(
            title: '来源与元信息',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _MetaRow(label: '来源标识', value: skill.origin.shortSummary),
                if (skill.license.isNotEmpty)
                  _MetaRow(label: '许可证', value: skill.license),
                if (skill.treeSha256.isNotEmpty)
                  _MetaRow(
                    label: '目录树哈希',
                    value: skill.treeSha256.length > 16
                        ? '${skill.treeSha256.substring(0, 16)}…'
                        : skill.treeSha256,
                    mono: true,
                  ),
                if (skill.tags.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final tag in skill.tags)
                        McpTagPill(
                          label: '#$tag',
                          color: c.textSecondary,
                          background: c.surfaceSubtle,
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildDistributionTab(
    BuildContext context,
    QingyaPalette c,
    SkillState state,
    SkillRecord skill,
    SkillMachineStatus? activeMachine,
    List<SkillMachineStatus> machines,
    List<SkillConflict> conflicts,
    bool desktopEdit,
  ) {
    final repo = ref.read(skillRepositoryProvider.notifier);
    final rawClients = activeMachine?.clients ?? const <SkillClientStatus>[];
    final isProjectSkill = skill.scope == kSkillScopeProject;
    final clients = [
      for (final cl in rawClients)
        if (isProjectSkill
            ? (cl.environment == kSkillClientEnvProject &&
                cl.projectId.trim() == skill.projectId.trim())
            : cl.environment != kSkillClientEnvProject)
          cl,
    ];

    // 严格收敛为当前设备在「代理」页已接管的代理清单，避免未接管历史代理混入开关列表
    final managedForMachine = activeMachine != null
        ? state.settings.managedClientsFor(activeMachine.machineId)
        : <String>{
            for (final list in state.settings.managedClients.values) ...list,
          }.toList();
    final managedSet = managedForMachine.toSet();
    final sharedDirs = <String, Set<String>>{};
    for (final cl in clients) {
      if (!managedSet.contains(cl.clientId)) continue;
      final peers = cl.sharedWithClients.where(managedSet.contains).toList();
      if (peers.isEmpty) continue;
      final key = cl.canonicalDir.isNotEmpty ? cl.canonicalDir : cl.skillsDir;
      sharedDirs.putIfAbsent(key, () => <String>{})
        ..add(cl.clientId)
        ..addAll(peers);
    }
    sharedDirs.removeWhere((_, ids) => ids.length < 2);
    final clientIds = managedForMachine.toList()..sort();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (conflicts.isNotEmpty) ...[
          for (final conf in conflicts) ...[
            _ConflictResolutionCard(
              conflict: conf,
              desktopEdit: desktopEdit,
              onAction: (act) => unawaited(_resolveConflict(conf, act)),
            ),
            const SizedBox(height: 12),
          ],
        ],
        if (sharedDirs.isNotEmpty) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: c.primarySoft,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.link_rounded, size: 16, color: c.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '共享物理目录引用计数联动',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.primary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      for (final e in sharedDirs.entries)
                        Text(
                          '${e.value.map(skillClientDisplayName).join(' · ')} 共享 ${e.key}，当最后一个关联代理关闭时才会移除物理投影。',
                          style: TextStyle(
                            fontSize: 11.5,
                            height: 1.4,
                            color: c.textSecondary,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
        DashboardCard(
          title: '编码代理启用矩阵',
          subtitle: activeMachine != null
              ? '当前设备：${activeMachine.displayName}（仅列出已接管代理）'
              : '全设备默认分发矩阵（仅列出已接管代理）',
          child: clientIds.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '当前设备尚未接管任何编码代理，请先前往「代理」页添加。',
                          style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                        ),
                      ),
                      if (desktopEdit) ...[
                        const SizedBox(width: 10),
                        McpSoftActionButton(
                          label: '前往代理页',
                          icon: Icons.arrow_forward_rounded,
                          primary: true,
                          compact: true,
                          onTap: () {
                            final stack = QingyaDrawerStack.maybeOf(context);
                            if (stack != null) {
                              stack.closeAll();
                            } else {
                              Navigator.of(context).pop();
                            }
                            navigateToAgents(
                              context,
                              ref,
                              machineId: activeMachine?.machineId,
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                )
              : Column(
                  children: [
                    for (var i = 0; i < clientIds.length; i++) ...[
                      if (i > 0) Divider(height: 1, color: c.divider),
                      Builder(
                        builder: (_) {
                          final cid = clientIds[i];
                          final matched = clients
                              .where((e) => e.clientId == cid)
                              .firstOrNull;
                          final enabled = state.isAssignedEnabled(
                            skill.id,
                            cid,
                            machineId: activeMachine?.machineId ?? '',
                            scope: normalizeSkillAssignmentScope(skill.scope),
                            projectId: skill.scope == kSkillScopeProject
                                ? skill.projectId
                                : '',
                          );
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Row(
                        children: [
                          AgentIcon(
                            agent: skillClientAgentSlug(cid),
                            size: 18,
                            framed: true,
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
                                        skillClientDisplayName(
                                          cid,
                                          fallback: matched?.displayName ?? '',
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                    ),
                                    if (matched != null &&
                                        matched.effectiveDeployMode
                                            .isNotEmpty) ...[
                                      const SizedBox(width: 6),
                                      SkillDeployModePill(
                                        mode: matched.effectiveDeployMode,
                                      ),
                                    ],
                                  ],
                                ),
                                if (matched != null &&
                                    matched.skillsDir.isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    matched.skillsDir,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: qingyaMonoStyle(
                                      size: 11,
                                      color: c.textTertiary,
                                      tabular: false,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          Switch.adaptive(
                            value: enabled,
                            onChanged: (next) => unawaited(
                              repo.toggleAssignment(
                                skillId: skill.id,
                                clientId: cid,
                                enabled: next,
                                machineId: skill.scope == kSkillScopeDeviceLocal
                                    ? (skill.machineId.isNotEmpty
                                        ? skill.machineId
                                        : (activeMachine?.machineId ?? ''))
                                    : '',
                                scope: normalizeSkillAssignmentScope(
                                  skill.scope,
                                ),
                                projectId: skill.scope == kSkillScopeProject
                                    ? skill.projectId
                                    : '',
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ],
          ),
        ),
        if (desktopEdit) ...[
          const SizedBox(height: 12),
          DashboardCard(
            title: '作用域与分发策略',
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '技能作用域',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      SegmentedToggle<String>(
                        compact: true,
                        value: skill.scope,
                        options: const [
                          (kSkillScopeGlobal, '全设备'),
                          (kSkillScopeDeviceLocal, '仅本机'),
                          (kSkillScopeProject, '项目级'),
                        ],
                        onChanged: (sc) => unawaited(
                          _changeSkillScope(
                            skill,
                            sc,
                            activeMachine,
                            machines,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '单技能覆盖策略',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    SegmentedToggle<String>(
                      compact: true,
                      value: skill.deployMode.isEmpty
                          ? kSkillDeployModeAuto
                          : skill.deployMode,
                      options: const [
                        (kSkillDeployModeAuto, '跟随'),
                        (kSkillDeployModeSymlink, '软链'),
                        (kSkillDeployModeCopy, '副本'),
                      ],
                      onChanged: (mode) => unawaited(
                        repo.updateSkillRecord(
                          skill.copyWith(
                            deployMode:
                                mode == kSkillDeployModeAuto ? '' : mode,
                          ),
                          optimistic: true,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
        if (machines.isNotEmpty) ...[
          const SizedBox(height: 12),
          DashboardCard(
            title: '多设备同步状态',
            child: Column(
              children: [
                for (var i = 0; i < machines.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      children: [
                        McpStatusDot(
                          color: machines[i].online ? c.done : c.offline,
                          size: 7,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                machines[i].displayName,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                              Text(
                                '配置 v${machines[i].configVersion} · 已部署 ${machines[i].deployedCount}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        SkillSyncStatePill(syncState: machines[i].syncState),
                        const SizedBox(width: 8),
                        McpSoftActionButton(
                          label: '同步',
                          compact: true,
                          onTap: machines[i].online
                              ? () => unawaited(
                                    repo.triggerSync(
                                      machineId: machines[i].machineId,
                                    ),
                                  )
                              : null,
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildFilesTab(
    BuildContext context,
    QingyaPalette c,
    SkillRecord skill,
  ) {
    final files = skill.files.isNotEmpty
        ? skill.files
        : const [SkillFileEntry(path: 'SKILL.md', size: 0)];

    return DashboardCard(
      title: '技能包目录文件清单',
      subtitle: '点击任意文件只读审查源码（单文件按安全上限 48 KiB 按需拉取）',
      child: Column(
        children: [
          for (var i = 0; i < files.length; i++) ...[
            if (i > 0) Divider(height: 1, color: c.divider),
            InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              onTap: () => unawaited(_openFileViewer(skill, files[i])),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
                child: Row(
                  children: [
                    Icon(
                      files[i].path.endsWith('.md')
                          ? Icons.description_outlined
                          : (files[i].isExecutable
                              ? Icons.terminal_rounded
                              : Icons.insert_drive_file_outlined),
                      size: 17,
                      color: files[i].isExecutable
                          ? c.working
                          : c.textSecondary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            files[i].path,
                            style: qingyaMonoStyle(
                              size: 12.5,
                              color: c.textPrimary,
                              tabular: false,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            [
                              if (files[i].size > 0)
                                formatSkillBytes(files[i].size),
                              if (files[i].mode.isNotEmpty) files[i].mode,
                              if (files[i].isExecutable) '可执行脚本',
                              if (files[i].isBinary) '二进制',
                            ].join(' · '),
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: c.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 同抽屉下钻只读文件审查面板（支持 `QingyaDrawerStack` 面包屑返回）。
class SkillFileReadOnlyPanel extends ConsumerStatefulWidget {
  const SkillFileReadOnlyPanel({
    super.key,
    required this.machineId,
    required this.skill,
    required this.file,
  });

  final String machineId;
  final SkillRecord skill;
  final SkillFileEntry file;

  @override
  ConsumerState<SkillFileReadOnlyPanel> createState() =>
      _SkillFileReadOnlyPanelState();
}

class _SkillFileReadOnlyPanelState
    extends ConsumerState<SkillFileReadOnlyPanel> {
  bool _loading = true;
  SkillReadFileResult? _result;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _load() async {
    final res = await ref.read(skillRepositoryProvider.notifier).readSkillFile(
          machineId: widget.machineId,
          skill: widget.skill,
          relativePath: widget.file.path,
        );
    if (!mounted) return;
    setState(() {
      _result = res;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final inDrawer = QingyaDrawerStack.maybeOf(context) != null;
    final isMarkdown = widget.file.path.toLowerCase().endsWith('.md');

    return Material(
      color: Colors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!inDrawer)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.file.path,
                      style: qingyaMonoStyle(
                        size: 13.5,
                        weight: FontWeight.w600,
                        color: c.textPrimary,
                        tabular: false,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
            ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: _loading
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 40),
                      child: Center(
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : _buildBody(context, c, isMarkdown),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    QingyaPalette c,
    bool isMarkdown,
  ) {
    final res = _result;
    if (res == null || !res.ok) {
      return McpInlineErrorBanner(
        message: res?.error.isNotEmpty == true ? res!.error : '未能读取文件内容',
      );
    }
    if (res.binary) {
      return DashboardCard(
        title: widget.file.path,
        child: Text(
          '该文件为二进制资源（${formatSkillBytes(res.totalBytes)}），出于安全原因仅支持元信息核对，不支持文本预览。',
          style: TextStyle(fontSize: 13, color: c.textSecondary),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (res.truncated) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            margin: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: c.workingSoft,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
            ),
            child: Text(
              '文件总大小 ${formatSkillBytes(res.totalBytes)}，已按 48 KiB 安全限额截断展示。',
              style: TextStyle(fontSize: 12, color: c.working),
            ),
          ),
        ],
        DashboardCard(
          title: widget.file.path,
          subtitle:
              '只读审查 · ${formatSkillBytes(res.readBytes > 0 ? res.readBytes : res.content.length)}',
          trailing: IconButton(
            tooltip: '复制代码',
            visualDensity: VisualDensity.compact,
            onPressed: () =>
                copySkillText(context, widget.file.path, res.content),
            icon: Icon(Icons.copy_rounded, size: 16, color: c.textSecondary),
          ),
          child: isMarkdown
              ? QingyaMarkdownView(
                  data: res.content,
                  selectable: true,
                  showSourceToggle: true,
                )
              : Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    border: Border.all(color: c.hairline, width: 0.85),
                  ),
                  child: SelectableText(
                    res.content,
                    style: qingyaMonoStyle(
                      size: 12.5,
                      color: c.textPrimary,
                      height: 1.55,
                      tabular: false,
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

class _ConflictResolutionCard extends StatelessWidget {
  const _ConflictResolutionCard({
    required this.conflict,
    required this.desktopEdit,
    required this.onAction,
  });

  final SkillConflict conflict;
  final bool desktopEdit;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.confirmSoft.withValues(alpha: c.isDark ? 0.55 : 0.7),
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.confirm.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.warning_amber_rounded, size: 17, color: c.confirm),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '冲突拦截：${skillConflictKindLabel(conflict.kind)}',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: c.confirm,
                  ),
                ),
              ),
              McpTagPill(
                label: skillClientDisplayName(conflict.clientId),
                color: c.confirm,
                background: c.card,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            conflict.targetPath,
            style: qingyaMonoStyle(
              size: 11.5,
              color: c.textPrimary,
              tabular: false,
            ),
          ),
          if (conflict.message.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              skillConflictMessageText(conflict),
              style: TextStyle(
                fontSize: 12,
                height: 1.45,
                color: c.textSecondary,
              ),
            ),
          ],
          const SizedBox(height: 10),
          if (!desktopEdit)
            const QingyaDesktopOnlyHintCard(
              compact: true,
              title: '冲突覆盖与回写请在桌面端裁决',
              message: '手机端仅展示冲突详情，避免误覆盖本地修改。',
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                McpSoftActionButton(
                  label: '保留本地',
                  icon: Icons.shield_outlined,
                  compact: true,
                  onTap: () => onAction(kSkillConflictActionKeepLocal),
                ),
                McpSoftActionButton(
                  label: '回写中心库',
                  icon: Icons.cloud_upload_outlined,
                  primary: true,
                  compact: true,
                  onTap: () => onAction(kSkillConflictActionAdoptToHub),
                ),
                McpSoftActionButton(
                  label: '备份后覆盖',
                  icon: Icons.restore_page_outlined,
                  danger: true,
                  compact: true,
                  onTap: () =>
                      onAction(kSkillConflictActionSnapshotAndOverwrite),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _AuditFindingsCard extends StatelessWidget {
  const _AuditFindingsCard({required this.audit});

  final SkillAuditSummary audit;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return DashboardCard(
      title: '静态安全审计明细',
      trailing: SkillAuditBadge(audit: audit),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < audit.findings.length; i++) ...[
            if (i > 0) Divider(height: 12, color: c.divider),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                McpTagPill(
                  label: skillAuditSeverityLabel(audit.findings[i].severity),
                  color: audit.findings[i].severity == kSkillAuditSeverityHigh
                      ? c.confirm
                      : c.working,
                  background:
                      audit.findings[i].severity == kSkillAuditSeverityHigh
                          ? c.confirmSoft
                          : c.workingSoft,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        skillAuditFindingTitle(audit.findings[i]),
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      if (audit.findings[i].filePath.isNotEmpty)
                        Text(
                          '${audit.findings[i].filePath}${audit.findings[i].line > 0 ? ':${audit.findings[i].line}' : ''}',
                          style: qingyaMonoStyle(
                            size: 11,
                            color: c.textTertiary,
                            tabular: false,
                          ),
                        ),
                      if (audit.findings[i].description.isNotEmpty)
                        Text(
                          skillAuditFindingDescription(audit.findings[i]),
                          style: TextStyle(
                            fontSize: 11.5,
                            height: 1.4,
                            color: c.textSecondary,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({
    required this.label,
    required this.value,
    this.mono = false,
  });

  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          SizedBox(
            width: 82,
            child: Text(
              label,
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: mono
                  ? qingyaMonoStyle(
                      size: 12,
                      color: c.textPrimary,
                      tabular: false,
                    )
                  : TextStyle(fontSize: 12.5, color: c.textPrimary),
            ),
          ),
        ],
      ),
    );
  }
}

class _ScopeProjectPickerSheet extends StatefulWidget {
  const _ScopeProjectPickerSheet({
    required this.initialProjectId,
    required this.projectOptions,
  });

  final String initialProjectId;
  final List<(String, String)> projectOptions;

  @override
  State<_ScopeProjectPickerSheet> createState() =>
      _ScopeProjectPickerSheetState();
}

class _ScopeProjectPickerSheetState extends State<_ScopeProjectPickerSheet> {
  late final TextEditingController _ctrl =
      TextEditingController(text: widget.initialProjectId);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '绑定逻辑项目 ID',
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '项目级技能必须绑定已注册的逻辑项目 ID，开启后才写入对应项目目录。',
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
            if (widget.projectOptions.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final (id, label) in widget.projectOptions)
                    FilterPill(
                      label: label,
                      selected: _ctrl.text.trim() == id,
                      onTap: () => Navigator.of(context).pop(id),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('skill_scope_project_input'),
              controller: _ctrl,
              style: qingyaMonoStyle(
                size: 13,
                color: c.textPrimary,
                tabular: false,
              ),
              decoration: const InputDecoration(
                labelText: '逻辑项目 ID',
                hintText: '例如：agent-status',
                isDense: true,
              ),
            ),
            const SizedBox(height: 14),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                McpSoftActionButton(
                  label: '取消',
                  compact: true,
                  onTap: () => Navigator.of(context).pop(),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '确认绑定',
                  primary: true,
                  compact: true,
                  onTap: () {
                    final id = _ctrl.text.trim();
                    if (id.isEmpty) return;
                    Navigator.of(context).pop(id);
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
