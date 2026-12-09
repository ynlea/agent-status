import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../mcp/mcp_common_widgets.dart';

/// 桌面端本机技能扫描去重合并与一键导入向导。
Future<SkillImportCommitResult?> showSkillImportWizardDialog(
  BuildContext context, {
  required String machineId,
  required String machineName,
}) {
  return showQingyaAdaptiveSheet<SkillImportCommitResult>(
    context: context,
    desktopMaxWidth: 680,
    mobileHeightFactor: 0.90,
    expandMobileHeight: true,
    builder: (_) => _SkillImportWizardBody(
      machineId: machineId,
      machineName: machineName,
    ),
  );
}

class _SkillImportWizardBody extends ConsumerStatefulWidget {
  const _SkillImportWizardBody({
    required this.machineId,
    required this.machineName,
  });

  final String machineId;
  final String machineName;

  @override
  ConsumerState<_SkillImportWizardBody> createState() =>
      _SkillImportWizardBodyState();
}

class _SkillImportWizardBodyState
    extends ConsumerState<_SkillImportWizardBody> {
  bool _scanning = false;
  bool _importing = false;
  String? _error;
  SkillScanResult? _scan;
  String _scope = kSkillScopeGlobal;
  bool _relinkSources = true;

  /// 按 slug 记录选中的代表候选 ID（同一 slug 多份一致副本默认折叠为 1 条并保留全部目标代理）。
  final Map<String, String> _selectedBySlug = <String, String>{};
  final Set<String> _enabledSlugs = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_runScan());
    });
  }

  Future<void> _runScan() async {
    setState(() {
      _scanning = true;
      _error = null;
    });
    final res = await ref
        .read(skillRepositoryProvider.notifier)
        .scanMachine(widget.machineId);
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
    final grouped = _groupedCandidates(res);
    for (final entry in grouped.entries) {
      final first = entry.value.first;
      _selectedBySlug[entry.key] = first.id;
      if (!first.alreadyInHub && !first.readOnly) {
        _enabledSlugs.add(entry.key);
      }
    }
    setState(() {
      _scan = res;
      _scanning = false;
    });
  }

  Map<String, List<SkillScanCandidate>> _groupedCandidates(
    SkillScanResult scan,
  ) {
    final map = <String, List<SkillScanCandidate>>{};
    for (final c in scan.candidates) {
      map.putIfAbsent(c.slug, () => <SkillScanCandidate>[]).add(c);
    }
    return map;
  }

  SkillScanDuplicateGroup? _dupGroupFor(String slug) {
    final scan = _scan;
    if (scan == null) return null;
    for (final g in scan.duplicateGroups) {
      if (g.slug == slug) return g;
    }
    return null;
  }

  Future<void> _commitImport() async {
    final scan = _scan;
    if (scan == null || _enabledSlugs.isEmpty) return;
    final grouped = _groupedCandidates(scan);
    final imports = <SkillImportSelection>[];
    for (final slug in _enabledSlugs) {
      final list = grouped[slug];
      if (list == null || list.isEmpty) continue;
      final chosenId = _selectedBySlug[slug] ?? list.first.id;
      final chosen =
          list.where((e) => e.id == chosenId).firstOrNull ?? list.first;
      final targetClients = <String>{for (final item in list) item.clientId}
          .toList()
        ..sort();
      imports.add(
        SkillImportSelection(
          candidateId: chosen.id,
          slug: chosen.slug,
          sourcePath: chosen.sourcePath,
          scope: _scope,
          projectId: chosen.projectId,
          targetClients: targetClients,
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
    if (res == null || !res.ok) {
      setState(() {
        _error = res?.error.isNotEmpty == true
            ? res!.error
            : (ref.read(skillRepositoryProvider).error ?? '导入未完成，请重试');
      });
      return;
    }
    Navigator.of(context).pop(res);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final scan = _scan;
    final grouped = scan == null
        ? const <String, List<SkillScanCandidate>>{}
        : _groupedCandidates(scan);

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
                        '一键扫描去重导入 · ${widget.machineName}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '按目录树 SHA-256 自动合并多代理同名重复副本，纳入中央库统一分发。',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '重新扫描',
                  onPressed: _scanning ? null : () => unawaited(_runScan()),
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
            child: _scanning
                ? const Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(strokeWidth: 2),
                        SizedBox(height: 12),
                        Text('正在扫描本机各编码代理技能目录并计算内容哈希...'),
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
                        if (grouped.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 32),
                            child: Center(
                              child: Text(
                                '未发现新的未纳管技能目录。',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          )
                        else ...[
                          Row(
                            children: [
                              Text(
                                '导入作用域',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                              const SizedBox(width: 10),
                              SegmentedToggle<String>(
                                compact: true,
                                value: _scope,
                                options: const [
                                  (kSkillScopeGlobal, '全设备同步'),
                                  (kSkillScopeDeviceLocal, '仅本机'),
                                ],
                                onChanged: (v) => setState(() => _scope = v),
                              ),
                              const Spacer(),
                              FilterPill(
                                label: _relinkSources
                                    ? '导入后自动收口回链'
                                    : '保留原目录不回链',
                                selected: _relinkSources,
                                onTap: () => setState(
                                  () => _relinkSources = !_relinkSources,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          for (final entry in grouped.entries) ...[
                            _buildGroupCard(c, entry.key, entry.value),
                            const SizedBox(height: 10),
                          ],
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
                Text(
                  '已选 ${_enabledSlugs.length} / ${grouped.length} 个技能',
                  style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                ),
                const Spacer(),
                McpSoftActionButton(
                  label: '取消',
                  compact: true,
                  onTap: _importing ? null : () => Navigator.of(context).pop(),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '确认导入 (${_enabledSlugs.length})',
                  icon: Icons.download_done_rounded,
                  primary: true,
                  loading: _importing,
                  compact: true,
                  onTap: (_importing || _enabledSlugs.isEmpty)
                      ? null
                      : () => unawaited(_commitImport()),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGroupCard(
    QingyaPalette c,
    String slug,
    List<SkillScanCandidate> candidates,
  ) {
    final dup = _dupGroupFor(slug);
    final selectedId = _selectedBySlug[slug] ?? candidates.first.id;
    final checked = _enabledSlugs.contains(slug);
    final identical = dup?.identicalContent ??
        candidates.map((e) => e.treeSha256).toSet().length <= 1;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(
          color: checked ? c.primary.withValues(alpha: 0.45) : c.hairline,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Checkbox(
                value: checked,
                visualDensity: VisualDensity.compact,
                onChanged: (v) {
                  setState(() {
                    if (v == true) {
                      _enabledSlugs.add(slug);
                    } else {
                      _enabledSlugs.remove(slug);
                    }
                  });
                },
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          candidates.first.displayName,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(width: 6),
                        McpTagPill(
                          label: slug,
                          color: c.textSecondary,
                          background: c.surfaceSubtle,
                          mono: true,
                        ),
                      ],
                    ),
                    if (candidates.first.description.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        candidates.first.description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                      ),
                    ],
                  ],
                ),
              ),
              if (candidates.length > 1)
                McpTagPill(
                  label: identical
                      ? '${candidates.length} 份相同内容 · 自动去重'
                      : '${candidates.length} 份存在差异 · 请选基准',
                  color: identical ? c.done : c.working,
                  background: identical ? c.doneSoft : c.workingSoft,
                ),
            ],
          ),
          const SizedBox(height: 8),
          for (final cand in candidates)
            Padding(
              padding: const EdgeInsets.only(left: 28, top: 4),
              child: InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                onTap: () => setState(() => _selectedBySlug[slug] = cand.id),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: selectedId == cand.id
                        ? c.primarySoft.withValues(alpha: 0.6)
                        : c.surfaceSubtle.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  ),
                  child: Row(
                    children: [
                      if (!identical && candidates.length > 1) ...[
                        Icon(
                          selectedId == cand.id
                              ? Icons.radio_button_checked_rounded
                              : Icons.radio_button_off_rounded,
                          size: 15,
                          color: selectedId == cand.id
                              ? c.primary
                              : c.textTertiary,
                        ),
                        const SizedBox(width: 6),
                      ],
                      AgentIcon(
                        agent: skillClientAgentSlug(cand.clientId),
                        size: 14,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        skillClientDisplayName(cand.clientId),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          cand.sourcePath,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: qingyaMonoStyle(
                            size: 11,
                            color: c.textTertiary,
                            tabular: false,
                          ),
                        ),
                      ),
                      Text(
                        '${cand.fileCount} 文件',
                        style: TextStyle(fontSize: 11, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
