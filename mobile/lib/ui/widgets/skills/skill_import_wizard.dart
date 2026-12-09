import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../theme/qingya_theme.dart';
import '../../pages/agents_page.dart';
import '../common/agent_icon.dart';
import '../common/glass_surface.dart';
import '../common/qingya_form_widgets.dart';
import '../mcp/mcp_common_widgets.dart';

/// 本机技能扫描与一键导入弹窗（自动隐藏已导入技能，合并相同目录副本）。
Future<SkillImportCommitResult?> showSkillImportWizardDialog(
  BuildContext context, {
  required String machineId,
  required String machineName,
  String projectId = '',
  String projectName = '',
}) {
  return showQingyaAdaptiveSheet<SkillImportCommitResult>(
    context: context,
    desktopMaxWidth: 580,
    mobileHeightFactor: 0.86,
    builder: (_) => _SkillImportWizardBody(
      machineId: machineId,
      machineName: machineName,
      projectId: projectId,
      projectName: projectName,
    ),
  );
}

class _SkillImportWizardBody extends ConsumerStatefulWidget {
  const _SkillImportWizardBody({
    required this.machineId,
    required this.machineName,
    this.projectId = '',
    this.projectName = '',
  });

  final String machineId;
  final String machineName;
  final String projectId;
  final String projectName;

  @override
  ConsumerState<_SkillImportWizardBody> createState() =>
      _SkillImportWizardBodyState();
}

class _SkillImportWizardBodyState
    extends ConsumerState<_SkillImportWizardBody> {
  bool _scanning = false;
  bool _importing = false;
  bool _advancedExpanded = false;
  String? _error;
  SkillScanResult? _scan;
  SkillImportCommitResult? _result;
  late String _scope = widget.projectId.trim().isNotEmpty
      ? kSkillScopeProject
      : kSkillScopeGlobal;
  String _conflictPolicy = kSkillImportConflictPolicySkip;
  bool _relinkSources = true;

  /// 按 slug 记录选中的基准候选 ID（存在多版本差异时供用户切换）。
  final Map<String, String> _selectedBySlug = <String, String>{};
  final Set<String> _enabledSlugs = <String>{};
  final Set<String> _allowHighRiskSlugs = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_runScan());
    });
  }

  /// 构建当前技能库中已存在的 slug 集合（用于实时过滤已导入项）。
  Set<String> _collectHubSlugs(List<SkillRecord> skills) {
    return <String>{
      for (final s in skills)
        if (s.slug.trim().isNotEmpty) s.slug.trim().toLowerCase(),
    };
  }

  bool _isAlreadyImported(SkillScanCandidate c, Set<String> hubSlugs) {
    if (c.alreadyInHub) return true;
    if (c.state == kSkillTargetStateManagedClean) return true;
    final normalized = c.slug.trim().toLowerCase();
    return normalized.isNotEmpty && hubSlugs.contains(normalized);
  }

  ({
    Map<String, List<SkillScanCandidate>> groups,
    int hiddenImportedCount,
  }) _partitionCandidates(SkillScanResult scan, Set<String> hubSlugs) {
    final groups = <String, List<SkillScanCandidate>>{};
    final hiddenSlugs = <String>{};
    for (final c in scan.candidates) {
      if (_isAlreadyImported(c, hubSlugs)) {
        hiddenSlugs.add(c.slug);
        continue;
      }
      groups.putIfAbsent(c.slug, () => <SkillScanCandidate>[]).add(c);
    }
    hiddenSlugs.removeAll(groups.keys);
    return (groups: groups, hiddenImportedCount: hiddenSlugs.length);
  }

  Future<void> _runScan() async {
    setState(() {
      _scanning = true;
      _error = null;
      _result = null;
    });
    final res = await ref.read(skillRepositoryProvider.notifier).scanMachine(
          widget.machineId,
          includeUnmanaged: false,
          projectId: widget.projectId,
        );
    if (!mounted) return;
    if (res == null) {
      setState(() {
        _scanning = false;
        _error = ref.read(skillRepositoryProvider).error ?? '未能获取本机扫描结果';
      });
      return;
    }
    _selectedBySlug.clear();
    _enabledSlugs.clear();
    _allowHighRiskSlugs.clear();
    final hubSlugs = _collectHubSlugs(ref.read(skillRepositoryProvider).skills);
    final partitioned = _partitionCandidates(res, hubSlugs);
    for (final entry in partitioned.groups.entries) {
      final first = entry.value.first;
      _selectedBySlug[entry.key] = first.id;
      final blockedRisk = first.audit.blockedByDefault || first.audit.isHighRisk;
      if (!first.readOnly && !blockedRisk) {
        _enabledSlugs.add(entry.key);
      }
    }
    setState(() {
      _scan = res;
      _scanning = false;
    });
  }

  Future<void> _openAddAgentThenRescan() async {
    final added = await showAddWorkspaceAgentSheet(
      context,
      machineId: widget.machineId,
      machineName: widget.machineName,
    );
    if (added == true && mounted) {
      await _runScan();
    }
  }

  SkillScanDuplicateGroup? _dupGroupFor(String slug) {
    final scan = _scan;
    if (scan == null) return null;
    for (final g in scan.duplicateGroups) {
      if (g.slug == slug) return g;
    }
    return null;
  }

  SkillScanCandidate _chosenCandidate(
    String slug,
    List<SkillScanCandidate> candidates,
  ) {
    final selectedId = _selectedBySlug[slug] ?? candidates.first.id;
    return candidates.where((e) => e.id == selectedId).firstOrNull ??
        candidates.first;
  }

  bool _isGroupHighRisk(String slug, List<SkillScanCandidate> candidates) {
    final chosen = _chosenCandidate(slug, candidates);
    return chosen.audit.blockedByDefault || chosen.audit.isHighRisk;
  }

  void _toggleSlug(String slug, bool enable, {required bool isHighRisk}) {
    setState(() {
      if (enable) {
        _enabledSlugs.add(slug);
        if (isHighRisk) {
          _allowHighRiskSlugs.add(slug);
        }
      } else {
        _enabledSlugs.remove(slug);
        _allowHighRiskSlugs.remove(slug);
      }
    });
  }

  void _toggleSelectAll(Map<String, List<SkillScanCandidate>> grouped) {
    final autoSelectable = <String>[
      for (final entry in grouped.entries)
        if (!_isGroupHighRisk(entry.key, entry.value) &&
            !_chosenCandidate(entry.key, entry.value).readOnly)
          entry.key,
    ];
    final targetPool =
        autoSelectable.isNotEmpty ? autoSelectable : grouped.keys.toList();
    final allSelected =
        targetPool.isNotEmpty && targetPool.every(_enabledSlugs.contains);
    setState(() {
      if (allSelected) {
        _enabledSlugs.clear();
        _allowHighRiskSlugs.clear();
      } else {
        for (final slug in targetPool) {
          _enabledSlugs.add(slug);
          if (_isGroupHighRisk(slug, grouped[slug]!)) {
            _allowHighRiskSlugs.add(slug);
          }
        }
      }
    });
  }

  Future<void> _commitImport() async {
    final scan = _scan;
    if (scan == null) return;
    final hubSlugs = _collectHubSlugs(ref.read(skillRepositoryProvider).skills);
    final grouped = _partitionCandidates(scan, hubSlugs).groups;
    final selectedSlugs =
        _enabledSlugs.where(grouped.containsKey).toList(growable: false);
    if (selectedSlugs.isEmpty) return;

    final overwrite = _conflictPolicy == kSkillImportConflictPolicyOverwrite;
    final imports = <SkillImportSelection>[];
    for (final slug in selectedSlugs) {
      final list = grouped[slug];
      if (list == null || list.isEmpty) continue;
      final chosen = _chosenCandidate(slug, list);
      final targetClients = <String>{
        for (final item in list)
          if (item.clientId.trim().isNotEmpty) item.clientId,
      }.toList()
        ..sort();
      final relinkPaths = <String>{
        chosen.sourcePath,
        for (final item in list)
          if (item.sourcePath.trim().isNotEmpty) item.sourcePath,
      }.toList();
      final lockedProjectId = widget.projectId.trim();
      imports.add(
        SkillImportSelection(
          candidateId: chosen.id,
          slug: chosen.slug,
          sourcePath: chosen.sourcePath,
          relinkPaths: relinkPaths,
          scope: lockedProjectId.isNotEmpty ? kSkillScopeProject : _scope,
          projectId:
              lockedProjectId.isNotEmpty ? lockedProjectId : chosen.projectId,
          targetClients: targetClients,
          overwrite: overwrite,
          conflictPolicy: _conflictPolicy,
          allowHighRisk: _allowHighRiskSlugs.contains(slug),
          relinkSources: _relinkSources,
        ),
      );
    }
    if (imports.isEmpty) return;
    setState(() {
      _importing = true;
      _error = null;
    });
    final res = await ref
        .read(skillRepositoryProvider.notifier)
        .importCommit(widget.machineId, imports);
    if (!mounted) return;
    setState(() => _importing = false);
    if (res == null) {
      setState(() {
        _error = ref.read(skillRepositoryProvider).error ?? '导入未完成，请重试';
      });
      return;
    }
    if (!res.ok && res.items.isEmpty) {
      setState(() {
        _error = res.error.isNotEmpty
            ? res.error
            : (ref.read(skillRepositoryProvider).error ?? '导入未完成，请重试');
      });
      return;
    }
    setState(() => _result = res);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final scan = _scan;
    final result = _result;
    final skillState = ref.watch(skillRepositoryProvider);
    final managedIds = skillState.settings.managedClientsFor(widget.machineId);
    final hubSlugs = _collectHubSlugs(skillState.skills);
    final partitioned = scan == null
        ? (
            groups: const <String, List<SkillScanCandidate>>{},
            hiddenImportedCount: 0,
          )
        : _partitionCandidates(scan, hubSlugs);
    final grouped = partitioned.groups;
    final hiddenImportedCount = partitioned.hiddenImportedCount;
    final selectedCount = _enabledSlugs.where(grouped.containsKey).length;

    final targetName = widget.projectName.trim().isNotEmpty
        ? widget.projectName.trim()
        : (widget.projectId.trim().isNotEmpty
            ? widget.projectId.trim()
            : widget.machineName);

    final title = result != null
        ? '导入结果'
        : (widget.projectId.trim().isNotEmpty ? '扫描项目技能' : '扫描本机技能');

    final String subtitle;
    if (result != null || _scanning) {
      subtitle = targetName;
    } else if (grouped.isNotEmpty && hiddenImportedCount > 0) {
      subtitle = '$targetName · 已隐藏 $hiddenImportedCount 个已导入技能';
    } else {
      subtitle = targetName;
    }

    return QingyaModalScaffold(
      title: title,
      subtitle: subtitle,
      headerTrailing: result == null
          ? IconButton(
              tooltip: '重新扫描',
              visualDensity: VisualDensity.compact,
              onPressed: _scanning ? null : () => unawaited(_runScan()),
              icon: Icon(
                Icons.refresh_rounded,
                size: 18,
                color: c.textSecondary,
              ),
            )
          : null,
      errorText: _error,
      bodyPadding: const EdgeInsets.fromLTRB(22, 14, 22, 18),
      onCancel: _importing ? null : () => Navigator.of(context).pop(result),
      footerLeading: result != null
          ? Text(
              '共处理 ${result.items.length} 项',
              style: TextStyle(fontSize: 12.5, color: c.textSecondary),
            )
          : (grouped.isNotEmpty
              ? Text(
                  '已选 $selectedCount / ${grouped.length} 项',
                  style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                )
              : null),
      cancelLabel: result != null ? null : '取消',
      extraActions: result != null
          ? [
              McpSoftActionButton(
                label: '继续扫描',
                icon: Icons.refresh_rounded,
                compact: true,
                onTap: () => unawaited(_runScan()),
              ),
            ]
          : const [],
      confirmLabel: result != null
          ? '完成'
          : (grouped.isNotEmpty ? '确认导入 ($selectedCount)' : null),
      confirmIcon:
          result != null ? Icons.check_rounded : Icons.download_done_rounded,
      confirmLoading: _importing,
      onConfirm: result != null
          ? () => Navigator.of(context).pop(result)
          : ((_importing || selectedCount == 0)
              ? null
              : () => unawaited(_commitImport())),
      child: result != null
          ? _buildResultSummary(c, result)
          : _scanning
              ? _buildScanningState(c)
              : _buildScanBody(
                  c,
                  managedIds: managedIds,
                  scan: scan,
                  grouped: grouped,
                  hiddenImportedCount: hiddenImportedCount,
                ),
    );
  }

  Widget _buildScanningState(QingyaPalette c) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 42),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(height: 12),
          Text(
            '正在扫描本机技能目录…',
            style: TextStyle(fontSize: 13, color: c.textSecondary),
          ),
        ],
      ),
    );
  }

  Widget _buildScanBody(
    QingyaPalette c, {
    required List<String> managedIds,
    required SkillScanResult? scan,
    required Map<String, List<SkillScanCandidate>> grouped,
    required int hiddenImportedCount,
  }) {
    if (managedIds.isEmpty &&
        (scan?.clients.isEmpty ?? true) &&
        grouped.isEmpty &&
        hiddenImportedCount == 0) {
      return _buildEmptyState(
        c,
        icon: Icons.add_circle_outline_rounded,
        title: '当前设备尚未添加代理',
        subtitle: '先添加本机已安装的编码代理，再扫描其技能目录。',
        action: McpSoftActionButton(
          label: '添加代理',
          icon: Icons.add_rounded,
          primary: true,
          compact: true,
          onTap: () => unawaited(_openAddAgentThenRescan()),
        ),
      );
    }

    if (grouped.isEmpty) {
      if (hiddenImportedCount > 0) {
        return _buildEmptyState(
          c,
          icon: Icons.check_circle_outline_rounded,
          iconColor: c.done,
          title: '本机技能均已导入',
          subtitle: '已隐藏 $hiddenImportedCount 个已在技能库中的技能。',
        );
      }
      return _buildEmptyState(
        c,
        icon: Icons.folder_open_rounded,
        title: '未发现新的本机技能',
        subtitle: '当前接管的代理目录下没有待导入的新技能。',
      );
    }

    final autoSelectable = <String>[
      for (final entry in grouped.entries)
        if (!_isGroupHighRisk(entry.key, entry.value) &&
            !_chosenCandidate(entry.key, entry.value).readOnly)
          entry.key,
    ];
    final targetPool =
        autoSelectable.isNotEmpty ? autoSelectable : grouped.keys.toList();
    final allSelected =
        targetPool.isNotEmpty && targetPool.every(_enabledSlugs.contains);
    final entries = grouped.entries.toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              onTap: () => _toggleSelectAll(grouped),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      allSelected
                          ? Icons.check_box_rounded
                          : Icons.check_box_outline_blank_rounded,
                      size: 18,
                      color: allSelected ? c.primary : c.textTertiary,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      allSelected ? '取消全选' : '全选',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const Spacer(),
            if (widget.projectId.trim().isEmpty)
              QingyaOptionPills<String>(
                value: _scope,
                options: const [
                  (kSkillScopeGlobal, '全设备'),
                  (kSkillScopeDeviceLocal, '仅本机'),
                ],
                onChanged: (v) => setState(() => _scope = v),
              ),
          ],
        ),
        const SizedBox(height: 10),
        Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(color: c.hairline, width: 0.85),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < entries.length; i++) ...[
                if (i > 0)
                  Divider(height: 1, thickness: 0.8, color: c.divider),
                _buildSkillRow(c, entries[i].key, entries[i].value),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        QingyaFormAdvancedSection(
          title: '导入选项',
          summary:
              '${_relinkSources ? '关联中心库' : '保留原目录'} · ${_conflictPolicy == kSkillImportConflictPolicyOverwrite ? '同名覆盖' : '同名跳过'}',
          expanded: _advancedExpanded,
          onToggle: () =>
              setState(() => _advancedExpanded = !_advancedExpanded),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              QingyaSwitchRow(
                title: '导入后统一关联中心库',
                subtitle: '将原代理目录切换为统一托管链接，后续更新自动同步',
                value: _relinkSources,
                enclosed: false,
                compact: true,
                onChanged: (v) => setState(() => _relinkSources = v),
              ),
              const SizedBox(height: 12),
              QingyaOptionPills<String>(
                label: '遇到同名技能时',
                value: _conflictPolicy,
                options: const [
                  (kSkillImportConflictPolicySkip, '跳过并继续'),
                  (kSkillImportConflictPolicyOverwrite, '覆盖更新'),
                ],
                onChanged: (v) => setState(() => _conflictPolicy = v),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildEmptyState(
    QingyaPalette c, {
    required IconData icon,
    Color? iconColor,
    required String title,
    required String subtitle,
    Widget? action,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 34, horizontal: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 32, color: iconColor ?? c.textTertiary),
          const SizedBox(height: 10),
          Text(
            title,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: c.textTertiary),
          ),
          if (action != null) ...[
            const SizedBox(height: 14),
            action,
          ],
        ],
      ),
    );
  }

  Widget _buildSkillRow(
    QingyaPalette c,
    String slug,
    List<SkillScanCandidate> candidates,
  ) {
    final dup = _dupGroupFor(slug);
    final chosen = _chosenCandidate(slug, candidates);
    final checked = _enabledSlugs.contains(slug);
    final identical = dup?.identicalContent ??
        candidates.map((e) => e.treeSha256).toSet().length <= 1;
    final hasConflictVersions = !identical && candidates.length > 1;
    final isHighRisk =
        chosen.audit.blockedByDefault || chosen.audit.isHighRisk;
    final riskAllowed = _allowHighRiskSlugs.contains(slug);
    final showSlugSubtitle = slug.trim().isNotEmpty &&
        chosen.displayName.trim().toLowerCase() != slug.trim().toLowerCase();

    final uniqueClientIds = <String>[];
    for (final item in candidates) {
      if (item.clientId.trim().isNotEmpty &&
          !uniqueClientIds.contains(item.clientId)) {
        uniqueClientIds.add(item.clientId);
      }
    }
    final pathTooltip = candidates
        .map(
          (e) =>
              '${skillClientDisplayName(e.clientId)}: ${e.sourcePath}',
        )
        .join('\n');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: () => _toggleSlug(slug, !checked, isHighRisk: isHighRisk),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 10, 12, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Checkbox(
                  value: checked,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onChanged: (v) =>
                      _toggleSlug(slug, v == true, isHighRisk: isHighRisk),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text.rich(
                              TextSpan(
                                children: [
                                  TextSpan(
                                    text: chosen.displayName,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                  if (showSlugSubtitle)
                                    TextSpan(
                                      text: '  $slug',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w400,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                ],
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (isHighRisk) ...[
                            const SizedBox(width: 8),
                            McpTagPill(
                              label: '高风险',
                              color: c.confirm,
                              background: c.confirmSoft,
                            ),
                          ] else if (hasConflictVersions) ...[
                            const SizedBox(width: 8),
                            McpTagPill(
                              label: '多版本',
                              color: c.working,
                              background: c.workingSoft,
                            ),
                          ] else if (chosen.readOnly) ...[
                            const SizedBox(width: 8),
                            McpTagPill(
                              label: '只读',
                              color: c.textTertiary,
                              background: c.surfaceSubtle,
                            ),
                          ],
                        ],
                      ),
                      if (chosen.description.trim().isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          chosen.description.trim(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: c.textTertiary,
                            height: 1.3,
                          ),
                        ),
                      ],
                      const SizedBox(height: 5),
                      Tooltip(
                        message: pathTooltip,
                        waitDuration: const Duration(milliseconds: 350),
                        child: Wrap(
                          spacing: 10,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            for (final cid in uniqueClientIds)
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  AgentIcon(
                                    agent: skillClientAgentSlug(cid),
                                    size: 13,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    skillClientDisplayName(cid),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            if (candidates.length > 1 && identical)
                              Text(
                                '· ${candidates.length} 份相同内容已合并',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        if (isHighRisk)
          Padding(
            padding: const EdgeInsets.fromLTRB(44, 0, 12, 10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: c.confirmSoft.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Row(
                children: [
                  Icon(Icons.shield_outlined, size: 14, color: c.confirm),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      chosen.audit.findings.isNotEmpty
                          ? '检出高风险项：${skillAuditFindingTitle(chosen.audit.findings.first)}'
                          : '检出高风险特征，默认跳过',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: c.confirm),
                    ),
                  ),
                  const SizedBox(width: 8),
                  QingyaInlineGhostPill(
                    label: riskAllowed ? '已放行' : '允许导入',
                    accent: c.confirm,
                    onTap: () => _toggleSlug(
                      slug,
                      !riskAllowed,
                      isHighRisk: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (hasConflictVersions)
          Padding(
            padding: const EdgeInsets.fromLTRB(44, 0, 12, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '存在多个不同版本，请选择导入基准：',
                  style: TextStyle(fontSize: 11.5, color: c.working),
                ),
                const SizedBox(height: 5),
                for (final cand in candidates) ...[
                  InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    onTap: () =>
                        setState(() => _selectedBySlug[slug] = cand.id),
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: chosen.id == cand.id
                            ? c.primarySoft.withValues(alpha: 0.65)
                            : c.surfaceSubtle.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            chosen.id == cand.id
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_off_rounded,
                            size: 14,
                            color: chosen.id == cand.id
                                ? c.primary
                                : c.textTertiary,
                          ),
                          const SizedBox(width: 6),
                          AgentIcon(
                            agent: skillClientAgentSlug(cand.clientId),
                            size: 13,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            skillClientDisplayName(cand.clientId),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _shortPath(cand.sourcePath),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textTertiary,
                              ),
                            ),
                          ),
                          Text(
                            '${cand.fileCount} 文件',
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildResultSummary(QingyaPalette c, SkillImportCommitResult res) {
    final otherSkipped = (res.skipped - res.conflict - res.failed).clamp(0, 9999);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            McpTagPill(
              label: '新增 ${res.created}',
              color: c.done,
              background: c.doneSoft,
            ),
            if (res.updated > 0)
              McpTagPill(
                label: '更新 ${res.updated}',
                color: c.primary,
                background: c.primarySoft,
              ),
            if (res.conflict > 0)
              McpTagPill(
                label: '同名跳过 ${res.conflict}',
                color: c.working,
                background: c.workingSoft,
              ),
            if (otherSkipped > 0)
              McpTagPill(
                label: '已跳过 $otherSkipped',
                color: c.working,
                background: c.workingSoft,
              ),
            if (res.failed > 0)
              McpTagPill(
                label: '失败 ${res.failed}',
                color: c.confirm,
                background: c.confirmSoft,
              ),
            if (res.relinked > 0)
              Text(
                '已关联 ${res.relinked} 处目录',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
          ],
        ),
        if (res.items.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline, width: 0.85),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < res.items.length; i++) ...[
                  if (i > 0)
                    Divider(height: 1, thickness: 0.8, color: c.divider),
                  _buildResultItemRow(c, res.items[i]),
                ],
              ],
            ),
          ),
        ],
        if (res.warnings.isNotEmpty && res.items.isEmpty) ...[
          const SizedBox(height: 10),
          for (final w in res.warnings)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                '• $w',
                style: TextStyle(fontSize: 12, color: c.working),
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildResultItemRow(QingyaPalette c, SkillImportItemResult item) {
    final (Color fg, Color bg) = switch (item.status) {
      kSkillImportItemStatusCreated || kSkillImportItemStatusUpdated => (
          c.done,
          c.doneSoft,
        ),
      kSkillImportItemStatusConflict || kSkillImportItemStatusSkipped => (
          c.working,
          c.workingSoft,
        ),
      _ => (c.confirm, c.confirmSoft),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  item.slug.isNotEmpty ? item.slug : '(未命名)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              if (item.relinked > 0) ...[
                Text(
                  '关联 ${item.relinked} 处',
                  style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                ),
                const SizedBox(width: 8),
              ],
              McpTagPill(
                label: skillImportItemStatusLabel(item.status),
                color: fg,
                background: bg,
              ),
            ],
          ),
          if (item.reason.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              item.reason,
              style: TextStyle(fontSize: 11.5, color: c.textSecondary),
            ),
          ],
          for (final w in item.warnings) ...[
            const SizedBox(height: 3),
            Text(
              w,
              style: TextStyle(fontSize: 11.5, color: c.working),
            ),
          ],
        ],
      ),
    );
  }

  String _shortPath(String raw) {
    final normalized = raw.trim().replaceAll('\\', '/');
    final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
    if (parts.length <= 3) return raw.trim();
    return '…/${parts.sublist(parts.length - 3).join('/')}';
  }
}
