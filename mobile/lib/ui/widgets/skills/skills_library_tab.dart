import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/desktop_only_hint_card.dart';
import '../empty_state.dart';
import '../mcp/mcp_common_widgets.dart';
import 'skill_common_widgets.dart';
import 'skill_detail_drawer.dart';

enum _SkillScopeFilter { all, global, deviceLocal, project }

enum _SkillStatusFilter { all, updateAvailable, conflict, highRisk, disabled }

/// Tab 1（技能库）：
/// - 多机待同步/冲突飘条 + 搜索与作用域/代理/状态筛选
/// - >= 1040px 采用 `McpDataTableCard` 数据表；< 1040px 自动切换为独立卡片列表
/// - 手机端（< 720px）严格保持只读浏览 + 启停开关 + 触发同步边界
class SkillsLibraryTab extends ConsumerStatefulWidget {
  const SkillsLibraryTab({
    super.key,
    required this.state,
    required this.machine,
    this.onOpenImport,
    this.onJumpToDiscover,
  });

  final SkillState state;
  final SkillMachineStatus? machine;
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
    final repo = ref.read(skillRepositoryProvider.notifier);
    final selectedMid = widget.machine?.machineId ?? '';
    final allSkills = widget.state.skills;

    final knownAgents = <String>{
      for (final a in widget.state.assignments) a.clientId,
      for (final cl in widget.machine?.clients ?? const <SkillClientStatus>[])
        cl.clientId,
    }.toList()
      ..sort();

    final query = _searchCtrl.text.trim().toLowerCase();
    final visible = allSkills.where((skill) {
      if (skill.scope == kSkillScopeDeviceLocal &&
          skill.machineId.isNotEmpty &&
          selectedMid.isNotEmpty &&
          skill.machineId != selectedMid) {
        return false;
      }
      if (_scopeFilter == _SkillScopeFilter.global &&
          skill.scope != kSkillScopeGlobal) {
        return false;
      }
      if (_scopeFilter == _SkillScopeFilter.deviceLocal &&
          skill.scope != kSkillScopeDeviceLocal) {
        return false;
      }
      if (_scopeFilter == _SkillScopeFilter.project &&
          skill.scope != kSkillScopeProject) {
        return false;
      }
      if (_agentFilter.isNotEmpty) {
        final enabled = widget.state.isAssignedEnabled(
          skill.id,
          _agentFilter,
          machineId: selectedMid,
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
      if (_statusFilter == _SkillStatusFilter.highRisk &&
          !skill.audit.isHighRisk) {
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

    final conflictCount = widget.state.totalConflictCount;
    final pendingCount = widget.state.pendingSyncMachineCount;
    final busy = widget.state.busyHint != null;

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
            message: '支持查看 SKILL.md、审查文件清单、按代理启停与触发同步；安装、去重导入、冲突覆盖与删除请在轻芽桌面端操作。',
          ),
          const SizedBox(height: 12),
        ],
        _buildFilterToolbar(c, knownAgents),
        const SizedBox(height: 12),
        if (visible.isEmpty)
          DashboardCard(
            child: EmptyState(
              compact: true,
              icon: Icons.auto_awesome_outlined,
              title: allSkills.isEmpty ? '技能库尚为空' : '没有符合筛选条件的技能',
              subtitle: allSkills.isEmpty
                  ? (desktopEdit
                      ? '可点击「一键导入」纳管本机已有技能，或前往「发现安装」添加。'
                      : '请在轻芽桌面端导入或安装技能后再于手机端查看与启停。')
                  : '尝试清空搜索关键词或切换作用域与状态筛选。',
              action: desktopEdit && allSkills.isEmpty
                  ? Wrap(
                      spacing: 8,
                      children: [
                        if (widget.onOpenImport != null)
                          McpSoftActionButton(
                            label: '一键导入',
                            icon: Icons.auto_fix_high_rounded,
                            primary: true,
                            compact: true,
                            onTap: widget.onOpenImport,
                          ),
                        if (widget.onJumpToDiscover != null)
                          McpSoftActionButton(
                            label: '发现安装',
                            icon: Icons.explore_outlined,
                            compact: true,
                            onTap: widget.onJumpToDiscover,
                          ),
                      ],
                    )
                  : null,
            ),
          )
        else if (useTable)
          _buildDataTable(context, c, visible, selectedMid)
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < visible.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                _buildMobileCard(
                  context,
                  c,
                  visible[i],
                  selectedMid,
                  desktopEdit,
                ),
              ],
            ],
          ),
      ],
    );
  }

  Widget _buildFilterToolbar(QingyaPalette c, List<String> knownAgents) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _searchCtrl,
          onChanged: (_) => setState(() {}),
          style: TextStyle(fontSize: 13.5, color: c.textPrimary),
          decoration: InputDecoration(
            hintText: '搜索技能名称、slug、标签或来源...',
            hintStyle: TextStyle(fontSize: 13, color: c.textTertiary),
            prefixIcon:
                Icon(Icons.search_rounded, size: 18, color: c.textTertiary),
            suffixIcon: _searchCtrl.text.isNotEmpty
                ? IconButton(
                    icon: Icon(
                      Icons.close_rounded,
                      size: 16,
                      color: c.textTertiary,
                    ),
                    onPressed: () {
                      _searchCtrl.clear();
                      setState(() {});
                    },
                  )
                : null,
            isDense: true,
            filled: true,
            fillColor: c.card,
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              borderSide: BorderSide(color: c.hairline),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              borderSide: BorderSide(color: c.hairline),
            ),
          ),
        ),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              FilterPill(
                label: '全部作用域',
                selected: _scopeFilter == _SkillScopeFilter.all,
                onTap: () =>
                    setState(() => _scopeFilter = _SkillScopeFilter.all),
              ),
              const SizedBox(width: 6),
              FilterPill(
                label: '全设备',
                selected: _scopeFilter == _SkillScopeFilter.global,
                onTap: () =>
                    setState(() => _scopeFilter = _SkillScopeFilter.global),
              ),
              const SizedBox(width: 6),
              FilterPill(
                label: '仅本机',
                selected: _scopeFilter == _SkillScopeFilter.deviceLocal,
                onTap: () => setState(
                  () => _scopeFilter = _SkillScopeFilter.deviceLocal,
                ),
              ),
              const SizedBox(width: 6),
              FilterPill(
                label: '项目级',
                selected: _scopeFilter == _SkillScopeFilter.project,
                onTap: () =>
                    setState(() => _scopeFilter = _SkillScopeFilter.project),
              ),
              const SizedBox(width: 12),
              FilterPill(
                label: '有更新',
                selected: _statusFilter == _SkillStatusFilter.updateAvailable,
                onTap: () => setState(
                  () => _statusFilter =
                      _statusFilter == _SkillStatusFilter.updateAvailable
                          ? _SkillStatusFilter.all
                          : _SkillStatusFilter.updateAvailable,
                ),
              ),
              const SizedBox(width: 6),
              FilterPill(
                label: '存在冲突',
                selected: _statusFilter == _SkillStatusFilter.conflict,
                onTap: () => setState(
                  () => _statusFilter =
                      _statusFilter == _SkillStatusFilter.conflict
                          ? _SkillStatusFilter.all
                          : _SkillStatusFilter.conflict,
                ),
              ),
              if (knownAgents.isNotEmpty) ...[
                const SizedBox(width: 12),
                for (final cid in knownAgents) ...[
                  FilterPill(
                    label: skillClientDisplayName(cid),
                    agent: skillClientAgentSlug(cid),
                    selected: _agentFilter == cid,
                    onTap: () => setState(
                      () => _agentFilter = _agentFilter == cid ? '' : cid,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDataTable(
    BuildContext context,
    QingyaPalette c,
    List<SkillRecord> items,
    String selectedMid,
  ) {
    return McpDataTableCard(
      header: const Row(
        children: [
          Expanded(flex: 32, child: McpTableHeadCell(label: '技能 / 说明')),
          Expanded(flex: 14, child: McpTableHeadCell(label: '作用域')),
          Expanded(flex: 16, child: McpTableHeadCell(label: '来源')),
          Expanded(flex: 20, child: McpTableHeadCell(label: '启用代理')),
          Expanded(flex: 14, child: McpTableHeadCell(label: '状态')),
          SizedBox(width: 68, child: McpTableHeadCell(label: '操作', alignEnd: true)),
        ],
      ),
      rows: [
        for (final skill in items)
          _buildTableRow(context, c, skill, selectedMid),
      ],
    );
  }

  Widget _buildTableRow(
    BuildContext context,
    QingyaPalette c,
    SkillRecord skill,
    String selectedMid,
  ) {
    final enabledClients = widget.state.enabledClientsForSkill(
      skill.id,
      machineId: selectedMid,
    );
    final conflicts = widget.state.conflictsForSkill(
      skill,
      machineId: selectedMid,
    );

    return InkWell(
      onTap: () => unawaited(
        showSkillDetailPanel(
          context,
          skill: skill,
          machineId: selectedMid,
          initialTab: conflicts.isNotEmpty ? 1 : 0,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Expanded(
              flex: 32,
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
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        skill.slug,
                        style: qingyaMonoStyle(
                          size: 11,
                          color: c.textTertiary,
                          tabular: false,
                        ),
                      ),
                    ],
                  ),
                  if (skill.description.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      skill.description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: c.textSecondary),
                    ),
                  ],
                ],
              ),
            ),
            Expanded(
              flex: 14,
              child: Align(
                alignment: Alignment.centerLeft,
                child: SkillScopePill(scope: skill.scope),
              ),
            ),
            Expanded(
              flex: 16,
              child: Text(
                skillSourceKindLabel(
                  skill.origin.kind,
                  marketName: skill.origin.marketName,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, color: c.textSecondary),
              ),
            ),
            Expanded(
              flex: 20,
              child: enabledClients.isEmpty
                  ? Text(
                      '未分配代理',
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    )
                  : Wrap(
                      spacing: 5,
                      runSpacing: 4,
                      children: [
                        for (final cid in enabledClients.take(5))
                          Tooltip(
                            message: skillClientDisplayName(cid),
                            child: AgentIcon(
                              agent: skillClientAgentSlug(cid),
                              size: 16,
                              framed: true,
                            ),
                          ),
                        if (enabledClients.length > 5)
                          McpTagPill(
                            label: '+${enabledClients.length - 5}',
                            color: c.textSecondary,
                            background: c.surfaceSubtle,
                          ),
                      ],
                    ),
            ),
            Expanded(
              flex: 14,
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  if (conflicts.isNotEmpty)
                    McpTagPill(
                      label: '${conflicts.length} 冲突',
                      color: c.confirm,
                      background: c.confirmSoft,
                    )
                  else if (skill.updateAvailable)
                    McpTagPill(
                      label: '可更新',
                      color: c.working,
                      background: c.workingSoft,
                    )
                  else
                    SkillAuditBadge(audit: skill.audit),
                ],
              ),
            ),
            SizedBox(
              width: 68,
              child: Align(
                alignment: Alignment.centerRight,
                child: Text(
                  '详情 ›',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.primary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMobileCard(
    BuildContext context,
    QingyaPalette c,
    SkillRecord skill,
    String selectedMid,
    bool desktopEdit,
  ) {
    final enabledClients = widget.state.enabledClientsForSkill(
      skill.id,
      machineId: selectedMid,
    );
    final conflicts = widget.state.conflictsForSkill(
      skill,
      machineId: selectedMid,
    );

    return DashboardCard(
      padding: const EdgeInsets.all(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        onTap: () => unawaited(
          showSkillDetailPanel(
            context,
            skill: skill,
            machineId: selectedMid,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    skill.displayName,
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
                SkillScopePill(scope: skill.scope),
              ],
            ),
            if (skill.description.isNotEmpty) ...[
              const SizedBox(height: 5),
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
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                McpTagPill(
                  label: skillSourceKindLabel(
                    skill.origin.kind,
                    marketName: skill.origin.marketName,
                  ),
                  color: c.textSecondary,
                  background: c.surfaceSubtle,
                ),
                if (conflicts.isNotEmpty)
                  McpTagPill(
                    label: '${conflicts.length} 冲突',
                    color: c.confirm,
                    background: c.confirmSoft,
                  ),
                if (skill.updateAvailable)
                  McpTagPill(
                    label: '有更新',
                    color: c.working,
                    background: c.workingSoft,
                  ),
                SkillAuditBadge(audit: skill.audit, hideWhenClean: true),
                for (final cid in enabledClients.take(4))
                  AgentIcon(
                    agent: skillClientAgentSlug(cid),
                    size: 15,
                    framed: true,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
