import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/desktop_only_hint_card.dart';
import '../empty_state.dart';
import '../mcp/mcp_common_widgets.dart';
import 'skill_common_widgets.dart';
import 'skill_detail_drawer.dart';

enum _SkillScopeFilter { all, global, deviceLocal }

enum _SkillStatusFilter { all, updateAvailable, conflict, disabled }

/// Tab 1（技能库，对标「工具服务」简化实现）：
/// - 仅展示当前设备默认作用域技能（全设备 + 仅本机），项目级技能彻底剥离至共用「项目」页
/// - 筛选栏与「启用代理」列严格收敛为当前设备在「代理」页已接管的代理（视图过滤，不删除其他设备分配）
/// - 宽屏（>=1040）呈现精简数据表并内置行内启停开关；中窄屏与手机端自动切为卡片列表
class SkillsLibraryTab extends ConsumerStatefulWidget {
  const SkillsLibraryTab({
    super.key,
    required this.state,
    required this.machine,
    this.onOpenAddSkill,
    this.onOpenImport,
    this.onJumpToDiscover,
  });

  final SkillState state;
  final SkillMachineStatus? machine;
  final VoidCallback? onOpenAddSkill;
  final VoidCallback? onOpenImport;
  final VoidCallback? onJumpToDiscover;

  @override
  ConsumerState<SkillsLibraryTab> createState() => _SkillsLibraryTabState();
}

class _SkillsLibraryTabState extends ConsumerState<SkillsLibraryTab> {
  final _searchCtrl = TextEditingController();
  _SkillScopeFilter _scopeFilter = _SkillScopeFilter.all;
  _SkillStatusFilter _statusFilter = _SkillStatusFilter.all;
  String _agentFilter = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final width = MediaQuery.sizeOf(context).width;
    final desktopEdit = isSkillDesktopEditMode(context);
    final useTable = width >= 1040;
    final inlineToolbar = width >= 960;
    final compactToolbar = width < 640;
    final repo = ref.read(skillRepositoryProvider.notifier);
    final selectedMid = widget.machine?.machineId ?? '';

    // 剥离项目级技能（归属共用「项目」页）及不属于当前设备的单机技能
    final defaultSkills = widget.state.skills.where((skill) {
      if (skill.scope == kSkillScopeProject) return false;
      if (skill.scope == kSkillScopeDeviceLocal &&
          skill.machineId.isNotEmpty &&
          selectedMid.isNotEmpty &&
          skill.machineId != selectedMid) {
        return false;
      }
      return true;
    }).toList();

    // 仅从当前设备在「代理」页已接管的代理生成筛选项
    final managedAgents = selectedMid.isNotEmpty
        ? (widget.state.settings.managedClientsFor(selectedMid)..sort())
        : (<String>{
            for (final list in widget.state.settings.managedClients.values)
              ...list,
          }.toList()
          ..sort());
    final activeAgentFilter =
        managedAgents.contains(_agentFilter) ? _agentFilter : '';

    final globalCount =
        defaultSkills.where((s) => s.scope == kSkillScopeGlobal).length;
    final localCount =
        defaultSkills.where((s) => s.scope == kSkillScopeDeviceLocal).length;
    final hasBothScopes = globalCount > 0 && localCount > 0;

    final updateCount = defaultSkills.where((s) => s.updateAvailable).length;
    final conflictSkillCount = defaultSkills
        .where(
          (s) => widget.state
              .conflictsForSkill(s, machineId: selectedMid)
              .isNotEmpty,
        )
        .length;
    final disabledCount = defaultSkills.where((s) => !s.enabled).length;

    final query = _searchCtrl.text.trim().toLowerCase();
    final visible = defaultSkills.where((skill) {
      if (_scopeFilter == _SkillScopeFilter.global &&
          skill.scope != kSkillScopeGlobal) {
        return false;
      }
      if (_scopeFilter == _SkillScopeFilter.deviceLocal &&
          skill.scope != kSkillScopeDeviceLocal) {
        return false;
      }
      if (activeAgentFilter.isNotEmpty) {
        final enabled = widget.state.isAssignedEnabled(
          skill.id,
          activeAgentFilter,
          machineId: selectedMid,
          scope: kSkillScopeGlobal,
        );
        if (!enabled) return false;
      }
      final conflicts = widget.state.conflictsForSkill(
        skill,
        machineId: selectedMid,
      );
      if (_statusFilter == _SkillStatusFilter.updateAvailable &&
          !skill.updateAvailable) {
        return false;
      }
      if (_statusFilter == _SkillStatusFilter.conflict && conflicts.isEmpty) {
        return false;
      }
      if (_statusFilter == _SkillStatusFilter.disabled && skill.enabled) {
        return false;
      }
      if (query.isNotEmpty && !skill.searchHaystack.contains(query)) {
        return false;
      }
      return true;
    }).toList();

    final hasActiveFilter = _scopeFilter != _SkillScopeFilter.all ||
        _statusFilter != _SkillStatusFilter.all ||
        activeAgentFilter.isNotEmpty ||
        query.isNotEmpty;
    final conflictCount = widget.state.totalConflictCount;
    final pendingCount = widget.state.pendingSyncMachineCount;
    final busy = widget.state.busyHint != null;

    void resetFilters() {
      _searchCtrl.clear();
      setState(() {
        _scopeFilter = _SkillScopeFilter.all;
        _statusFilter = _SkillStatusFilter.all;
        _agentFilter = '';
      });
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (conflictCount > 0 || pendingCount > 0) ...[
          SkillPendingSyncBanner(
            conflictCount: conflictCount,
            pendingCount: pendingCount,
            busy: busy,
            onSync: () => unawaited(repo.triggerSync(machineId: selectedMid)),
          ),
          const SizedBox(height: 12),
        ],
        if (!desktopEdit) ...[
          const QingyaDesktopOnlyHintCard(
            compact: true,
            title: '手机端为只读与快捷控台',
            message: '支持查看 SKILL.md、审查文件清单、启停开关与触发同步；安装、导入、冲突覆盖与删除请在轻芽桌面端操作。',
          ),
          const SizedBox(height: 12),
        ],
        if (defaultSkills.isNotEmpty || hasActiveFilter) ...[
          if (desktopEdit && defaultSkills.isNotEmpty) ...[
            _SkillLibraryPulseBar(
              totalCount: defaultSkills.length,
              enabledCount: defaultSkills.length - disabledCount,
              updateCount: updateCount,
              conflictCount: conflictSkillCount,
              visibleCount: visible.length,
              hasActiveFilter: hasActiveFilter,
            ),
            const SizedBox(height: 10),
          ],
          _buildFilterToolbar(
            c,
            totalCount: defaultSkills.length,
            globalCount: globalCount,
            localCount: localCount,
            hasBothScopes: hasBothScopes,
            updateCount: updateCount,
            conflictSkillCount: conflictSkillCount,
            disabledCount: disabledCount,
            managedAgents: managedAgents,
            activeAgentFilter: activeAgentFilter,
            hasActiveFilter: hasActiveFilter,
            inlineToolbar: inlineToolbar,
            compactToolbar: compactToolbar,
            onReset: resetFilters,
          ),
          const SizedBox(height: 12),
        ],
        QingyaFadeThroughSwitcher(
          child: visible.isEmpty
              ? KeyedSubtree(
                  key: ValueKey(
                    'skills-empty-${_scopeFilter.name}-${_statusFilter.name}-$activeAgentFilter-${defaultSkills.isEmpty}',
                  ),
                  child: DashboardCard(
                    child: EmptyState(
                      compact: true,
                      icon: Icons.auto_awesome_outlined,
                      title: defaultSkills.isEmpty ? 'SKILL 列表尚为空' : '没有符合筛选条件的技能',
                      subtitle: defaultSkills.isEmpty
                          ? (desktopEdit
                              ? '可点击「添加技能」粘贴地址或选择本地包安装，也可「一键导入」本机已有技能。'
                              : '请在桌面端导入或安装技能后再于手机端查看与启停。')
                          : '尝试清空搜索关键词或重置筛选条件。',
                      action: defaultSkills.isEmpty
                          ? (desktopEdit
                              ? Wrap(
                                  spacing: 8,
                                  children: [
                                    if (widget.onOpenAddSkill != null)
                                      McpSoftActionButton(
                                        label: '添加技能',
                                        icon: Icons.add_rounded,
                                        primary: true,
                                        compact: true,
                                        onTap: widget.onOpenAddSkill,
                                      ),
                                    if (widget.onOpenImport != null)
                                      McpSoftActionButton(
                                        label: '一键导入',
                                        icon: Icons.auto_fix_high_rounded,
                                        primary: widget.onOpenAddSkill == null,
                                        compact: true,
                                        onTap: widget.onOpenImport,
                                      ),
                                    if (widget.onJumpToDiscover != null)
                                      McpSoftActionButton(
                                        label: 'SKILL市场',
                                        icon: Icons.explore_outlined,
                                        compact: true,
                                        onTap: widget.onJumpToDiscover,
                                      ),
                                  ],
                                )
                              : null)
                          : McpSoftActionButton(
                              label: '重置筛选',
                              compact: true,
                              onTap: resetFilters,
                            ),
                    ),
                  ),
                )
              : useTable
                  ? KeyedSubtree(
                      key: ValueKey(
                        'skills-table-${_scopeFilter.name}-${_statusFilter.name}-$activeAgentFilter',
                      ),
                      child: _buildDataTable(
                        context,
                        c,
                        visible,
                        selectedMid,
                        busy,
                        repo,
                      ),
                    )
                  : Column(
                      key: ValueKey(
                        'skills-cards-${_scopeFilter.name}-${_statusFilter.name}-$activeAgentFilter',
                      ),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < visible.length; i++) ...[
                          if (i > 0) const SizedBox(height: 10),
                          RepaintBoundary(
                            child: QingyaEntrance(
                              key: ValueKey('skill-card-${visible[i].id}'),
                              index: i,
                              child: _buildMobileCard(
                                context,
                                c,
                                visible[i],
                                selectedMid,
                                busy,
                                repo,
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

  Widget _buildFilterToolbar(
    QingyaPalette c, {
    required int totalCount,
    required int globalCount,
    required int localCount,
    required bool hasBothScopes,
    required int updateCount,
    required int conflictSkillCount,
    required int disabledCount,
    required List<String> managedAgents,
    required String activeAgentFilter,
    required bool hasActiveFilter,
    required bool inlineToolbar,
    required bool compactToolbar,
    required VoidCallback onReset,
  }) {
    final searchField = SizedBox(
      height: 38,
      child: TextField(
        controller: _searchCtrl,
        onChanged: (_) => setState(() {}),
        style: TextStyle(fontSize: 13, color: c.textPrimary),
        decoration: InputDecoration(
          hintText: '搜索技能名称或说明...',
          hintStyle: TextStyle(fontSize: 13, color: c.textTertiary),
          filled: true,
          fillColor: c.card,
          prefixIcon: Icon(
            Icons.search_rounded,
            size: 17,
            color: c.textTertiary,
          ),
          suffixIcon: _searchCtrl.text.isEmpty
              ? null
              : IconButton(
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() {});
                  },
                  icon: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: c.textTertiary,
                  ),
                ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            borderSide: BorderSide(color: c.hairline),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            borderSide: BorderSide(
              color: c.primary.withValues(alpha: 0.72),
              width: 1.2,
            ),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 8,
          ),
        ),
      ),
    );

    final filterPills = Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        FilterPill(
          label: '全部',
          count: totalCount,
          selected: _scopeFilter == _SkillScopeFilter.all &&
              _statusFilter == _SkillStatusFilter.all &&
              activeAgentFilter.isEmpty,
          onTap: () => setState(() {
            _scopeFilter = _SkillScopeFilter.all;
            _statusFilter = _SkillStatusFilter.all;
            _agentFilter = '';
          }),
        ),
        if (hasBothScopes) ...[
          FilterPill(
            label: '全设备',
            count: globalCount,
            selected: _scopeFilter == _SkillScopeFilter.global,
            onTap: () => setState(
              () => _scopeFilter = _scopeFilter == _SkillScopeFilter.global
                  ? _SkillScopeFilter.all
                  : _SkillScopeFilter.global,
            ),
          ),
          FilterPill(
            label: '仅本机',
            count: localCount,
            dotColor: c.device,
            selected: _scopeFilter == _SkillScopeFilter.deviceLocal,
            onTap: () => setState(
              () => _scopeFilter =
                  _scopeFilter == _SkillScopeFilter.deviceLocal
                      ? _SkillScopeFilter.all
                      : _SkillScopeFilter.deviceLocal,
            ),
          ),
        ],
        if (updateCount > 0)
          FilterPill(
            label: '有更新',
            count: updateCount,
            dotColor: c.working,
            selected: _statusFilter == _SkillStatusFilter.updateAvailable,
            onTap: () => setState(
              () => _statusFilter =
                  _statusFilter == _SkillStatusFilter.updateAvailable
                      ? _SkillStatusFilter.all
                      : _SkillStatusFilter.updateAvailable,
            ),
          ),
        if (conflictSkillCount > 0)
          FilterPill(
            label: '存在冲突',
            count: conflictSkillCount,
            dotColor: c.confirm,
            selected: _statusFilter == _SkillStatusFilter.conflict,
            onTap: () => setState(
              () => _statusFilter =
                  _statusFilter == _SkillStatusFilter.conflict
                      ? _SkillStatusFilter.all
                      : _SkillStatusFilter.conflict,
            ),
          ),
        if (disabledCount > 0)
          FilterPill(
            label: '已停用',
            count: disabledCount,
            dotColor: c.offline,
            selected: _statusFilter == _SkillStatusFilter.disabled,
            onTap: () => setState(
              () => _statusFilter =
                  _statusFilter == _SkillStatusFilter.disabled
                      ? _SkillStatusFilter.all
                      : _SkillStatusFilter.disabled,
            ),
          ),
        for (final cid in managedAgents)
          FilterPill(
            label: skillClientDisplayName(cid),
            agent: skillClientAgentSlug(cid),
            selected: activeAgentFilter == cid,
            onTap: () => setState(
              () => _agentFilter = activeAgentFilter == cid ? '' : cid,
            ),
          ),
        if (hasActiveFilter)
          TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: onReset,
            child: const Text('重置', style: TextStyle(fontSize: 12)),
          ),
      ],
    );

    if (inlineToolbar) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(width: 280, child: searchField),
          const SizedBox(width: 12),
          Expanded(child: filterPills),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: searchField),
            if (!compactToolbar && hasActiveFilter) ...[
              const SizedBox(width: 8),
              TextButton(
                onPressed: onReset,
                child: const Text('重置'),
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),
        filterPills,
      ],
    );
  }

  static const int _kTableDescMaxChars = 64;
  static const double _kTableDescMaxWidth = 420;
  static const int _kCardDescMaxChars = 72;

  /// 将技能描述折叠为单行并按字符上限截断，避免长说明撑满列表视觉带宽。
  (String text, bool truncated) _truncateDescription(
    String raw, {
    required int maxChars,
  }) {
    final normalized = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    final runes = normalized.runes;
    if (runes.length <= maxChars) return (normalized, false);
    final clipped =
        String.fromCharCodes(runes.take(maxChars)).trimRight();
    return ('$clipped…', true);
  }

  bool _shouldShowSlug(SkillRecord skill) {
    final slug = skill.slug.trim();
    if (slug.isEmpty) return false;
    return slug.toLowerCase() != skill.displayName.trim().toLowerCase();
  }

  Widget _buildDataTable(
    BuildContext context,
    QingyaPalette c,
    List<SkillRecord> items,
    String selectedMid,
    bool busy,
    SkillRepository repo,
  ) {
    return McpDataTableCard(
      header: const Row(
        children: [
          Expanded(flex: 52, child: McpTableHeadCell(label: '技能')),
          SizedBox(width: 16),
          Expanded(flex: 20, child: McpTableHeadCell(label: '启用代理')),
          SizedBox(width: 16),
          SizedBox(width: 112, child: McpTableHeadCell(label: '状态')),
          SizedBox(width: 12),
          SizedBox(
            width: 82,
            child: McpTableHeadCell(label: '操作', alignEnd: true),
          ),
        ],
      ),
      rows: [
        for (var i = 0; i < items.length; i++)
          QingyaEntrance(
            key: ValueKey('skill-row-${items[i].id}'),
            index: i,
            offsetY: 6,
            child: _buildTableRow(context, c, items[i], selectedMid, busy, repo),
          ),
      ],
    );
  }

  Widget _buildTableRow(
    BuildContext context,
    QingyaPalette c,
    SkillRecord skill,
    String selectedMid,
    bool busy,
    SkillRepository repo,
  ) {
    final enabledClients = widget.state.enabledClientsForSkill(
      skill.id,
      machineId: selectedMid,
      scope: kSkillScopeGlobal,
      managedOnly: selectedMid.isNotEmpty,
    );
    final conflicts = widget.state.conflictsForSkill(
      skill,
      machineId: selectedMid,
    );
    final showSlug = _shouldShowSlug(skill);
    final showScopeTag = skill.scope != kSkillScopeGlobal;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.45),
        onTap: () => unawaited(
          showSkillDetailPanel(
            context,
            skill: skill,
            machineId: selectedMid,
            initialTab: conflicts.isNotEmpty ? 1 : 0,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          child: Row(
            children: [
              Expanded(
                flex: 52,
                child: Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: (skill.enabled && conflicts.isEmpty)
                            ? c.surfaceSubtle
                            : (conflicts.isNotEmpty
                                ? c.confirmSoft
                                : c.surfaceSubtle),
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        border: Border.all(
                          color: conflicts.isNotEmpty
                              ? c.confirm.withValues(alpha: 0.28)
                              : c.hairline,
                          width: 0.7,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        skillSemanticIcon(
                          skill.slug,
                          skill.displayName,
                          skill.description,
                        ),
                        size: 17,
                        color: conflicts.isNotEmpty
                            ? c.confirm
                            : (skill.enabled ? c.textSecondary : c.textTertiary),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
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
                                    color: skill.enabled
                                        ? c.textPrimary
                                        : c.textTertiary,
                                  ),
                                ),
                              ),
                              if (showSlug) ...[
                                const SizedBox(width: 7),
                                Text(
                                  skill.slug,
                                  style: qingyaMonoStyle(
                                    size: 11,
                                    color: c.textTertiary,
                                    tabular: false,
                                  ),
                                ),
                              ],
                              if (showScopeTag) ...[
                                const SizedBox(width: 7),
                                SkillScopePill(scope: skill.scope),
                              ],
                            ],
                          ),
                          if (skill.description.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Builder(
                              builder: (_) {
                                final fullDesc = skill.description
                                    .replaceAll(RegExp(r'\s+'), ' ')
                                    .trim();
                                final (shortDesc, truncated) =
                                    _truncateDescription(
                                  fullDesc,
                                  maxChars: _kTableDescMaxChars,
                                );
                                final textWidget = ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: _kTableDescMaxWidth,
                                  ),
                                  child: Text(
                                    shortDesc,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      height: 1.35,
                                      color: skill.enabled
                                          ? c.textSecondary
                                          : c.textTertiary,
                                    ),
                                  ),
                                );
                                if (!truncated) return textWidget;
                                return Tooltip(
                                  message: fullDesc,
                                  waitDuration:
                                      const Duration(milliseconds: 350),
                                  child: textWidget,
                                );
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                flex: 20,
                child: enabledClients.isEmpty
                    ? Text(
                        '未分配',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      )
                    : Opacity(
                        opacity: skill.enabled ? 1.0 : 0.45,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            for (final cid in enabledClients.take(6))
                              Tooltip(
                                message: skillClientDisplayName(cid),
                                child: AgentIcon(
                                  agent: skillClientAgentSlug(cid),
                                  size: 16,
                                  framed: false,
                                ),
                              ),
                            if (enabledClients.length > 6)
                              Text(
                                '+${enabledClients.length - 6}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                          ],
                        ),
                      ),
              ),
              const SizedBox(width: 16),
              SizedBox(
                width: 112,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _buildStatusIndicator(c, skill, conflicts),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 82,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Transform.scale(
                      scale: 0.78,
                      child: Switch(
                        value: skill.enabled,
                        onChanged: busy
                            ? null
                            : (next) => unawaited(
                                  repo.toggleSkillEnabled(skill, next),
                                ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: c.textTertiary,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 异常优先的克制状态展示：常态通过仅用柔和圆点+次要文字，风险/冲突/更新才亮出语义胶囊。
  Widget _buildStatusIndicator(
    QingyaPalette c,
    SkillRecord skill,
    List<SkillConflict> conflicts,
  ) {
    if (!skill.enabled) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          McpStatusDot(color: c.offline, size: 6.5),
          const SizedBox(width: 7),
          Text(
            '已停用',
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ],
      );
    }
    if (conflicts.isNotEmpty) {
      return McpTagPill(
        label: '${conflicts.length} 冲突',
        color: c.confirm,
        background: c.confirmSoft,
      );
    }
    if (skill.updateAvailable) {
      return McpTagPill(
        label: '可更新',
        color: c.working,
        background: c.workingSoft,
      );
    }
    final risk = skill.audit.riskLevel.trim().toLowerCase();
    if (risk == kSkillAuditSeverityHigh || risk == kSkillAuditSeverityMedium) {
      return SkillAuditBadge(audit: skill.audit);
    }
    return Tooltip(
      message: risk == kSkillAuditSeverityLow ? '静态审计低危提示' : '静态安全审计通过',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          McpStatusDot(
            color: risk == kSkillAuditSeverityLow ? c.primary : c.done,
            size: 6.5,
          ),
          const SizedBox(width: 7),
          Text(
            risk == kSkillAuditSeverityLow ? '低危提示' : '正常',
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
        ],
      ),
    );
  }

  Widget _buildMobileCard(
    BuildContext context,
    QingyaPalette c,
    SkillRecord skill,
    String selectedMid,
    bool busy,
    SkillRepository repo,
  ) {
    final enabledClients = widget.state.enabledClientsForSkill(
      skill.id,
      machineId: selectedMid,
      scope: kSkillScopeGlobal,
      managedOnly: selectedMid.isNotEmpty,
    );
    final conflicts = widget.state.conflictsForSkill(
      skill,
      machineId: selectedMid,
    );
    final showScopeTag = skill.scope != kSkillScopeGlobal;

    final Color? topAccent = conflicts.isNotEmpty
        ? c.confirm
        : (skill.updateAvailable
            ? c.working.withValues(alpha: 0.85)
            : (skill.enabled ? c.done.withValues(alpha: 0.50) : null));

    return DashboardCard(
      padding: EdgeInsets.zero,
      borderColor: conflicts.isNotEmpty
          ? c.confirm.withValues(alpha: 0.32)
          : null,
      child: InkWell(
        onTap: () => unawaited(
          showSkillDetailPanel(
            context,
            skill: skill,
            machineId: selectedMid,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (topAccent != null)
              SizedBox(
                height: conflicts.isNotEmpty ? 2.2 : 1.8,
                child: ColoredBox(color: topAccent),
              ),
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          border: Border.all(color: c.hairline, width: 0.7),
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          skillSemanticIcon(
                            skill.slug,
                            skill.displayName,
                            skill.description,
                          ),
                          size: 16,
                          color:
                              skill.enabled ? c.textSecondary : c.textTertiary,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                skill.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: skill.enabled
                                      ? c.textPrimary
                                      : c.textTertiary,
                                ),
                              ),
                            ),
                            if (showScopeTag) ...[
                              const SizedBox(width: 6),
                              SkillScopePill(scope: skill.scope),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 4),
                      Transform.scale(
                        scale: 0.78,
                        child: Switch(
                          value: skill.enabled,
                          onChanged: busy
                              ? null
                              : (next) => unawaited(
                                    repo.toggleSkillEnabled(skill, next),
                                  ),
                        ),
                      ),
                    ],
                  ),
                  if (skill.description.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      _truncateDescription(
                        skill.description,
                        maxChars: _kCardDescMaxChars,
                      ).$1,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: skill.enabled ? c.textSecondary : c.textTertiary,
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  const QingyaDashedDivider(),
                  const SizedBox(height: 7),
                  Row(
                    children: [
                      _buildStatusIndicator(c, skill, conflicts),
                      const Spacer(),
                      if (enabledClients.isEmpty)
                        Text(
                          '未分配',
                          style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                        )
                      else
                        Opacity(
                          opacity: skill.enabled ? 1.0 : 0.45,
                          child: Wrap(
                            spacing: 7,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              for (final cid in enabledClients.take(5))
                                AgentIcon(
                                  agent: skillClientAgentSlug(cid),
                                  size: 15,
                                  framed: false,
                                ),
                              if (enabledClients.length > 5)
                                Text(
                                  '+${enabledClients.length - 5}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: c.textTertiary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SkillLibraryPulseBar extends StatelessWidget {
  const _SkillLibraryPulseBar({
    required this.totalCount,
    required this.enabledCount,
    required this.updateCount,
    required this.conflictCount,
    required this.visibleCount,
    required this.hasActiveFilter,
  });

  final int totalCount;
  final int enabledCount;
  final int updateCount;
  final int conflictCount;
  final int visibleCount;
  final bool hasActiveFilter;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dotColor = conflictCount > 0
        ? c.confirm
        : (updateCount > 0
            ? c.working
            : (enabledCount > 0 ? c.done : c.textTertiary));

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
        children: [
          Expanded(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 6,
              children: [
                QingyaBreathingDot(
                  color: dotColor,
                  size: 7,
                  breathing: conflictCount > 0,
                ),
                const SizedBox(width: 8),
                statSpan('$totalCount', '项技能'),
                dotSep(),
                statSpan(
                  '$enabledCount/$totalCount',
                  '已启用',
                  valueColor: enabledCount > 0 ? c.done : c.textTertiary,
                ),
                if (updateCount > 0) ...[
                  dotSep(),
                  statSpan('$updateCount', '可更新', valueColor: c.working),
                ],
                if (conflictCount > 0) ...[
                  dotSep(),
                  statSpan('$conflictCount', '存在冲突', valueColor: c.confirm),
                ],
              ],
            ),
          ),
          if (hasActiveFilter) ...[
            const SizedBox(width: 10),
            Text(
              '匹配 $visibleCount 项',
              style: TextStyle(
                fontSize: 11.5,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
