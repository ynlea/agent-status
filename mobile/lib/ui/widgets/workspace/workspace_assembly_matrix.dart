import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../mcp/mcp_service_detail_sheet.dart';
import '../skills/skill_detail_drawer.dart';
import 'workspace_fleet_bar.dart';
import 'workspace_navigation.dart';

enum WorkspaceMatrixFilter { all, mcp, skill }

/// 代理装配矩阵列模型：代表一个受管编码代理。
class WorkspaceMatrixAgentColumn {
  const WorkspaceMatrixAgentColumn({
    required this.clientId,
    required this.label,
    required this.supportsMcp,
    required this.gatewayConfigured,
    required this.skillManaged,
  });

  final String clientId;
  final String label;
  final bool supportsMcp;
  final bool gatewayConfigured;
  final bool skillManaged;
}

class _EffectiveCell {
  const _EffectiveCell({
    required this.enabled,
    required this.isOverride,
  });

  final bool enabled;
  final bool isOverride;
}

sealed class _MatrixRowEntry {
  const _MatrixRowEntry();
}

class _GroupRowEntry extends _MatrixRowEntry {
  const _GroupRowEntry({
    required this.isMcp,
    required this.label,
    required this.count,
    required this.collapsed,
  });

  final bool isMcp;
  final String label;
  final int count;
  final bool collapsed;
}

class _McpRowEntry extends _MatrixRowEntry {
  const _McpRowEntry(this.upstream);
  final MCPUpstreamTemplate upstream;
}

class _SkillRowEntry extends _MatrixRowEntry {
  const _SkillRowEntry(this.skill);
  final SkillRecord skill;
}

/// 工作区「代理装配」固定高度矩阵视图：
/// - 冻结顶部代理表头与左侧能力资产列，内部支持双向滚动，底部横向滚动条常驻可见
/// - 点击顶部任意代理列头可滑出右侧代理详情抽屉（查看基础信息、关联能力与移除代理）
/// - 全局模式读写全局基线；单机模式读写本机差异覆写，覆写格采用柔和主色环与圆点标识
class WorkspaceAssemblyMatrix extends ConsumerStatefulWidget {
  const WorkspaceAssemblyMatrix({
    super.key,
    required this.machines,
    required this.scopeId,
    required this.activeMachine,
    required this.agents,
    required this.mcpState,
    required this.skillState,
    required this.desktopEdit,
    required this.onTapAgent,
  });

  final List<WorkspaceMachineItem> machines;
  final String scopeId;
  final WorkspaceMachineItem? activeMachine;
  final List<WorkspaceMatrixAgentColumn> agents;
  final McpGatewayState mcpState;
  final SkillState skillState;
  final bool desktopEdit;
  final ValueChanged<String> onTapAgent;

  @override
  ConsumerState<WorkspaceAssemblyMatrix> createState() =>
      _WorkspaceAssemblyMatrixState();
}

class _WorkspaceAssemblyMatrixState
    extends ConsumerState<WorkspaceAssemblyMatrix> {
  static const double _kAssetColWidth = 264.0;
  static const double _kMinAgentColWidth = 116.0;
  static const double _kHeaderHeight = 58.0;
  static const double _kGroupRowHeight = 36.0;
  static const double _kDataRowHeight = 44.0;

  final _searchCtrl = TextEditingController();
  final _headerHScrollCtrl = ScrollController();
  final _bodyHScrollCtrl = ScrollController();
  final _leftVScrollCtrl = ScrollController();
  final _rightVScrollCtrl = ScrollController();

  bool _syncingH = false;
  bool _syncingV = false;
  WorkspaceMatrixFilter _filter = WorkspaceMatrixFilter.all;
  bool _mcpCollapsed = false;
  bool _skillCollapsed = false;

  bool get _isGlobalMode =>
      widget.scopeId.isEmpty || widget.scopeId == kWorkspaceScopeAll;

  String get _effectiveMachineId =>
      _isGlobalMode ? '' : widget.scopeId.trim();

  @override
  void initState() {
    super.initState();
    _headerHScrollCtrl.addListener(_onHeaderHScroll);
    _bodyHScrollCtrl.addListener(_onBodyHScroll);
    _leftVScrollCtrl.addListener(_onLeftVScroll);
    _rightVScrollCtrl.addListener(_onRightVScroll);
  }

  void _onHeaderHScroll() {
    if (_syncingH || !_bodyHScrollCtrl.hasClients) return;
    _syncingH = true;
    _bodyHScrollCtrl.jumpTo(
      _headerHScrollCtrl.offset.clamp(
        _bodyHScrollCtrl.position.minScrollExtent,
        _bodyHScrollCtrl.position.maxScrollExtent,
      ),
    );
    _syncingH = false;
  }

  void _onBodyHScroll() {
    if (_syncingH || !_headerHScrollCtrl.hasClients) return;
    _syncingH = true;
    _headerHScrollCtrl.jumpTo(
      _bodyHScrollCtrl.offset.clamp(
        _headerHScrollCtrl.position.minScrollExtent,
        _headerHScrollCtrl.position.maxScrollExtent,
      ),
    );
    _syncingH = false;
  }

  void _onLeftVScroll() {
    if (_syncingV || !_rightVScrollCtrl.hasClients) return;
    _syncingV = true;
    _rightVScrollCtrl.jumpTo(
      _leftVScrollCtrl.offset.clamp(
        _rightVScrollCtrl.position.minScrollExtent,
        _rightVScrollCtrl.position.maxScrollExtent,
      ),
    );
    _syncingV = false;
  }

  void _onRightVScroll() {
    if (_syncingV || !_leftVScrollCtrl.hasClients) return;
    _syncingV = true;
    _leftVScrollCtrl.jumpTo(
      _rightVScrollCtrl.offset.clamp(
        _leftVScrollCtrl.position.minScrollExtent,
        _leftVScrollCtrl.position.maxScrollExtent,
      ),
    );
    _syncingV = false;
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _headerHScrollCtrl.dispose();
    _bodyHScrollCtrl.dispose();
    _leftVScrollCtrl.dispose();
    _rightVScrollCtrl.dispose();
    super.dispose();
  }

  /// 判断某项全局 MCP 服务在当前设备上是否报告错误/故障。
  bool _hasMcpError(MCPUpstreamTemplate u) {
    final sid = mcpServiceId(
      u.scope.trim().isEmpty ? kMCPScopeGlobal : u.scope.trim(),
      u.id,
    );
    for (final m in widget.machines) {
      if (!m.online) continue;
      if (!_isGlobalMode && m.machineId != _effectiveMachineId) continue;
      final detail = widget.mcpState.detailFor(m.machineId);
      for (final rt in detail?.upstreams ?? const <MCPUpstreamRuntime>[]) {
        if (rt.serviceId != sid) continue;
        final hl = rt.health.toLowerCase();
        final st = rt.status.toLowerCase();
        if (hl == 'error' ||
            hl == 'unhealthy' ||
            st == 'error' ||
            rt.lastError.trim().isNotEmpty) {
          return true;
        }
      }
    }
    return false;
  }

  _EffectiveCell _resolveMcpCell(MCPUpstreamTemplate u, String clientId) {
    final globalVal = u.agents.isVisibleTo(clientId);
    if (_isGlobalMode) {
      return _EffectiveCell(enabled: globalVal, isOverride: false);
    }
    final sid = mcpServiceId(
      u.scope.trim().isEmpty ? kMCPScopeGlobal : u.scope.trim(),
      u.id,
    );
    final ov = widget.mcpState.detailFor(_effectiveMachineId)?.override ??
        widget.mcpState.config?.overrideFor(_effectiveMachineId);
    final normClient = normalizeMcpVisibilityAgentId(clientId);
    final agentOvs = ov?.upstreamOverrides[sid]?.agentOverrides;
    if (agentOvs != null && agentOvs.containsKey(normClient)) {
      return _EffectiveCell(
        enabled: agentOvs[normClient]!,
        isOverride: true,
      );
    }
    return _EffectiveCell(enabled: globalVal, isOverride: false);
  }

  _EffectiveCell _resolveSkillCell(SkillRecord s, String clientId) {
    final normClient = clientId.trim().toLowerCase();
    bool? wildcard;
    bool? specific;
    for (final a in widget.skillState.assignments) {
      if (a.skillId != s.id) continue;
      if (normalizeSkillAssignmentScope(a.scope) != kSkillScopeGlobal) continue;
      if (a.clientId.trim().toLowerCase() != normClient) continue;
      if (!_isGlobalMode && a.machineId.trim() == _effectiveMachineId) {
        specific = a.enabled;
      } else if (a.isWildcardMachine) {
        wildcard = a.enabled;
      }
    }
    if (!_isGlobalMode && specific != null) {
      return _EffectiveCell(enabled: specific, isOverride: true);
    }
    return _EffectiveCell(enabled: wildcard ?? false, isOverride: false);
  }

  Future<void> _toggleMcpCell(
    MCPUpstreamTemplate u,
    WorkspaceMatrixAgentColumn agent,
    _EffectiveCell cur,
  ) async {
    if (!widget.desktopEdit) return;
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);
    if (_isGlobalMode) {
      await repo.setGlobalUpstreamAgentVisibility(
        u,
        agent.clientId,
        !cur.enabled,
      );
    } else {
      await repo.setDeviceUpstreamAgentVisibilityOverride(
        _effectiveMachineId,
        u,
        agent.clientId,
        !cur.enabled,
      );
    }
  }

  Future<void> _resetMcpOverride(
    MCPUpstreamTemplate u,
    WorkspaceMatrixAgentColumn agent,
  ) async {
    if (!widget.desktopEdit || _isGlobalMode) return;
    await ref
        .read(mcpGatewayRepositoryProvider.notifier)
        .setDeviceUpstreamAgentVisibilityOverride(
          _effectiveMachineId,
          u,
          agent.clientId,
          true,
          clear: true,
        );
  }

  Future<void> _toggleSkillCell(
    SkillRecord s,
    WorkspaceMatrixAgentColumn agent,
    _EffectiveCell cur,
  ) async {
    if (!widget.desktopEdit) return;
    final repo = ref.read(skillRepositoryProvider.notifier);
    await repo.toggleAssignment(
      skillId: s.id,
      clientId: agent.clientId,
      enabled: !cur.enabled,
      machineId: _isGlobalMode ? '' : _effectiveMachineId,
      clearMachineOverrides: _isGlobalMode,
    );
  }

  Future<void> _resetSkillOverride(
    SkillRecord s,
    WorkspaceMatrixAgentColumn agent,
  ) async {
    if (!widget.desktopEdit || _isGlobalMode) return;
    await ref
        .read(skillRepositoryProvider.notifier)
        .clearMachineAssignmentOverride(
          skillId: s.id,
          machineId: _effectiveMachineId,
          clientId: agent.clientId,
        );
  }

  void _openMcpDetail(MCPUpstreamTemplate u) {
    final target = widget.activeMachine ?? widget.machines.firstOrNull;
    if (target == null) return;
    final sc = u.scope.trim().isEmpty ? kMCPScopeGlobal : u.scope.trim();
    unawaited(
      showMcpServiceDetailSheet(
        context,
        machineId: target.machineId,
        machineName: target.displayName,
        serviceId: mcpServiceId(sc, u.id),
        upstreamId: u.id,
        isLocalOnly: false,
        machineOnline: target.online,
        aggregatedView: _isGlobalMode,
      ),
    );
  }

  void _openSkillDetail(SkillRecord s) {
    final target = widget.activeMachine ?? widget.machines.firstOrNull;
    if (target == null) return;
    unawaited(
      showSkillDetailPanel(
        context,
        skill: s,
        machineId: target.machineId,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final mcps = (widget.mcpState.config?.upstreams ??
            const <MCPUpstreamTemplate>[])
        .where((u) =>
            u.scope.trim().isEmpty || u.scope.trim() == kMCPScopeGlobal)
        .toList()
      ..sort((a, b) => a.displayTitle.compareTo(b.displayTitle));
    final skills = widget.skillState.skills
        .where((s) => s.scope == kSkillScopeGlobal)
        .toList()
      ..sort((a, b) => a.displayName.compareTo(b.displayName));

    final query = _searchCtrl.text.trim().toLowerCase();
    final filteredMcps = (_filter == WorkspaceMatrixFilter.all ||
            _filter == WorkspaceMatrixFilter.mcp)
        ? mcps.where((u) {
            if (query.isEmpty) return true;
            return u.displayTitle.toLowerCase().contains(query) ||
                u.id.toLowerCase().contains(query) ||
                u.description.toLowerCase().contains(query);
          }).toList()
        : const <MCPUpstreamTemplate>[];

    final filteredSkills = (_filter == WorkspaceMatrixFilter.all ||
            _filter == WorkspaceMatrixFilter.skill)
        ? skills.where((s) {
            if (query.isEmpty) return true;
            return s.displayName.toLowerCase().contains(query) ||
                s.slug.toLowerCase().contains(query) ||
                s.description.toLowerCase().contains(query);
          }).toList()
        : const <SkillRecord>[];

    final agentStats = <String, ({int mcpCount, int skillCount})>{};
    for (final a in widget.agents) {
      var mCnt = 0;
      var sCnt = 0;
      if (a.supportsMcp) {
        for (final u in mcps) {
          if (_resolveMcpCell(u, a.clientId).enabled) mCnt++;
        }
      }
      for (final s in skills) {
        if (_resolveSkillCell(s, a.clientId).enabled) sCnt++;
      }
      agentStats[a.clientId] = (mcpCount: mCnt, skillCount: sCnt);
    }

    final rows = <_MatrixRowEntry>[
      if (filteredMcps.isNotEmpty) ...[
        _GroupRowEntry(
          isMcp: true,
          label: 'MCP 服务',
          count: filteredMcps.length,
          collapsed: _mcpCollapsed,
        ),
        if (!_mcpCollapsed)
          for (final u in filteredMcps) _McpRowEntry(u),
      ],
      if (filteredSkills.isNotEmpty) ...[
        _GroupRowEntry(
          isMcp: false,
          label: 'SKILL 技能',
          count: filteredSkills.length,
          collapsed: _skillCollapsed,
        ),
        if (!_skillCollapsed)
          for (final s in filteredSkills) _SkillRowEntry(s),
      ],
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 精简工具栏（已移除按代理配置切换，点击表头代理即可查看详情与移除）
        Wrap(
          spacing: 10,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _CompactSegBar<WorkspaceMatrixFilter>(
                  value: _filter,
                  options: [
                    (
                      WorkspaceMatrixFilter.all,
                      '全部 ${mcps.length + skills.length}',
                    ),
                    (WorkspaceMatrixFilter.mcp, 'MCP ${mcps.length}'),
                    (WorkspaceMatrixFilter.skill, 'SKILL ${skills.length}'),
                  ],
                  onChanged: (f) => setState(() => _filter = f),
                ),
                SizedBox(
                  width: 210,
                  height: 32,
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (_) => setState(() {}),
                    style: TextStyle(fontSize: 12.5, color: c.textPrimary),
                    decoration: InputDecoration(
                      hintText: '筛选能力名称…',
                      hintStyle: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                      ),
                      prefixIcon: Icon(
                        Icons.search_rounded,
                        size: 15,
                        color: c.textTertiary,
                      ),
                      prefixIconConstraints:
                          const BoxConstraints(minWidth: 32, minHeight: 32),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 0,
                      ),
                      filled: true,
                      fillColor: c.card,
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        borderSide: BorderSide(color: c.hairline),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        borderSide: BorderSide(color: c.primary),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            Text(
              _isGlobalMode
                  ? '点击顶部代理名可查看基础信息或移除'
                  : '点击代理名可查看详情或移除 · 右键/长按蓝环格恢复全局',
              style: TextStyle(fontSize: 11.5, color: c.textTertiary),
            ),
          ],
        ),
        const SizedBox(height: 12),
        // 固定剩余高度矩阵卡片：冻结表头 + 冻结左列 + 内部双向滚动 + 底部常驻横向滚动条
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
              boxShadow: c.cardShadow,
            ),
            clipBehavior: Clip.antiAlias,
            child: widget.agents.isEmpty
                ? Center(
                    child: Text(
                      '当前设备尚未纳管编码代理，请点击右上角「添加代理」开始装配。',
                      style: TextStyle(fontSize: 13, color: c.textSecondary),
                    ),
                  )
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final rightViewportW = (constraints.maxWidth -
                              _kAssetColWidth)
                          .clamp(120.0, double.infinity);
                      final minRightContentW =
                          widget.agents.length * _kMinAgentColWidth;
                      final rightContentW = rightViewportW > minRightContentW
                          ? rightViewportW
                          : minRightContentW;
                      final agentColW = rightContentW / widget.agents.length;

                      return Column(
                        children: [
                          // 冻结顶栏
                          Container(
                            height: _kHeaderHeight,
                            decoration: BoxDecoration(
                              color: c.surfaceSubtle.withValues(
                                alpha: c.isDark ? 0.62 : 0.78,
                              ),
                              border: Border(
                                bottom: BorderSide(color: c.hairline),
                              ),
                            ),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: _kAssetColWidth,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                    ),
                                    child: Align(
                                      alignment: Alignment.centerLeft,
                                      child: Text(
                                        '能力资产 / 全网状态',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: c.textSecondary,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: SingleChildScrollView(
                                    controller: _headerHScrollCtrl,
                                    scrollDirection: Axis.horizontal,
                                    physics: const ClampingScrollPhysics(),
                                    child: Row(
                                      children: [
                                        for (final a in widget.agents)
                                          SizedBox(
                                            width: agentColW,
                                            height: _kHeaderHeight,
                                            child: _buildAgentHeaderCell(
                                              c,
                                              a,
                                              agentStats[a.clientId]!,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          // 中间可滚动主体（左列冻结 + 右侧网格双向滚动 + 底部常驻横向滚动条）
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                // 冻结左列
                                SizedBox(
                                  width: _kAssetColWidth,
                                  child: ScrollConfiguration(
                                    behavior: ScrollConfiguration.of(context)
                                        .copyWith(scrollbars: false),
                                    child: ListView.builder(
                                      controller: _leftVScrollCtrl,
                                      physics: const ClampingScrollPhysics(),
                                      itemCount: rows.length,
                                      itemBuilder: (context, idx) =>
                                          _buildLeftCell(c, rows[idx]),
                                    ),
                                  ),
                                ),
                                // 右侧网格（底部常驻横向滚动条）
                                Expanded(
                                  child: Scrollbar(
                                    controller: _bodyHScrollCtrl,
                                    thumbVisibility:
                                        rightContentW > rightViewportW,
                                    trackVisibility:
                                        rightContentW > rightViewportW,
                                    child: SingleChildScrollView(
                                      controller: _bodyHScrollCtrl,
                                      scrollDirection: Axis.horizontal,
                                      physics: const ClampingScrollPhysics(),
                                      child: SizedBox(
                                        width: rightContentW,
                                        child: Scrollbar(
                                          controller: _rightVScrollCtrl,
                                          child: ListView.builder(
                                            controller: _rightVScrollCtrl,
                                            physics:
                                                const ClampingScrollPhysics(),
                                            itemCount: rows.length,
                                            itemBuilder: (context, idx) =>
                                                _buildRightRow(
                                              c,
                                              rows[idx],
                                              agentColW,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildAgentHeaderCell(
    QingyaPalette c,
    WorkspaceMatrixAgentColumn a,
    ({int mcpCount, int skillCount}) stats,
  ) {
    return Tooltip(
      message: '点击查看 ${a.label} 基础信息或移除代理',
      waitDuration: const Duration(milliseconds: 280),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => widget.onTapAgent(a.clientId),
          hoverColor: c.surfaceHover.withValues(alpha: c.isDark ? 0.45 : 0.65),
          splashColor: c.primarySoft,
          highlightColor: c.surfaceHover.withValues(alpha: c.isDark ? 0.55 : 0.75),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: c.divider)),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AgentIcon(agent: a.clientId, size: 15),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        a.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  a.supportsMcp
                      ? '${stats.mcpCount} MCP · ${stats.skillCount} SK'
                      : '${stats.skillCount} SK',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: qingyaMonoStyle(
                    size: 10.5,
                    weight: FontWeight.w500,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLeftCell(QingyaPalette c, _MatrixRowEntry entry) {
    switch (entry) {
      case _GroupRowEntry():
        return InkWell(
          onTap: () => setState(() {
            if (entry.isMcp) {
              _mcpCollapsed = !_mcpCollapsed;
            } else {
              _skillCollapsed = !_skillCollapsed;
            }
          }),
          child: Container(
            height: _kGroupRowHeight,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.28 : 0.45),
              border: Border(bottom: BorderSide(color: c.divider)),
            ),
            child: Row(
              children: [
                Icon(
                  entry.collapsed
                      ? Icons.chevron_right_rounded
                      : Icons.expand_more_rounded,
                  size: 16,
                  color: c.textTertiary,
                ),
                const SizedBox(width: 6),
                Text(
                  entry.label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '(${entry.count})',
                  style: qingyaMonoStyle(
                    size: 11,
                    weight: FontWeight.w500,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        );
      case _McpRowEntry():
        final u = entry.upstream;
        final sc = u.scope.trim().isEmpty ? kMCPScopeGlobal : u.scope.trim();
        final dots = buildMcpFleetDots(
          c: c,
          machines: widget.machines,
          mcpState: widget.mcpState,
          serviceId: mcpServiceId(sc, u.id),
        );
        final hasErr = _hasMcpError(u);
        return Container(
          height: _kDataRowHeight,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.divider)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(QingyaRadius.xs),
                        onTap: () => _openMcpDetail(u),
                        child: Text(
                          u.displayTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                    ),
                    if (hasErr) ...[
                      const SizedBox(width: 6),
                      _TinyPill(
                        label: '故障',
                        color: c.confirm,
                        soft: c.confirmSoft,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              WorkspaceFleetDots(items: dots),
            ],
          ),
        );
      case _SkillRowEntry():
        final s = entry.skill;
        final dots = buildSkillFleetDots(
          c: c,
          machines: widget.machines,
          skillState: widget.skillState,
          skill: s,
        );
        return Container(
          height: _kDataRowHeight,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.divider)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(QingyaRadius.xs),
                        onTap: () => _openSkillDetail(s),
                        child: Text(
                          s.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                    ),
                    if (s.audit.isHighRisk) ...[
                      const SizedBox(width: 6),
                      _TinyPill(
                        label: '高危',
                        color: c.confirm,
                        soft: c.confirmSoft,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              WorkspaceFleetDots(items: dots),
            ],
          ),
        );
    }
  }

  Widget _buildRightRow(
    QingyaPalette c,
    _MatrixRowEntry entry,
    double agentColW,
  ) {
    switch (entry) {
      case _GroupRowEntry():
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() {
            if (entry.isMcp) {
              _mcpCollapsed = !_mcpCollapsed;
            } else {
              _skillCollapsed = !_skillCollapsed;
            }
          }),
          child: Container(
            height: _kGroupRowHeight,
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.28 : 0.45),
              border: Border(bottom: BorderSide(color: c.divider)),
            ),
          ),
        );
      case _McpRowEntry():
        final u = entry.upstream;
        return Container(
          height: _kDataRowHeight,
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.divider)),
          ),
          child: Row(
            children: [
              for (final a in widget.agents)
                SizedBox(
                  width: agentColW,
                  child: Container(
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      border: Border(
                        left: BorderSide(
                          color: c.divider.withValues(alpha: 0.6),
                        ),
                      ),
                    ),
                    child: !a.supportsMcp
                        ? Tooltip(
                            message: '该代理暂不支持 MCP 协议',
                            child: Text(
                              '—',
                              style: qingyaMonoStyle(
                                size: 12,
                                color: c.textTertiary,
                              ),
                            ),
                          )
                        : () {
                            final cell = _resolveMcpCell(u, a.clientId);
                            return _MatrixCheckboxCell(
                              checked: cell.enabled,
                              isOverride: cell.isOverride,
                              interactive: widget.desktopEdit,
                              tooltip: cell.isOverride
                                  ? '单机覆写生效中（点击切换，右键/长按恢复全局）'
                                  : (cell.enabled
                                      ? '已装配（点击关闭）'
                                      : '未装配（点击启用）'),
                              onTap: () =>
                                  unawaited(_toggleMcpCell(u, a, cell)),
                              onResetOverride: cell.isOverride
                                  ? () => unawaited(_resetMcpOverride(u, a))
                                  : null,
                            );
                          }(),
                  ),
                ),
            ],
          ),
        );
      case _SkillRowEntry():
        final s = entry.skill;
        return Container(
          height: _kDataRowHeight,
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.divider)),
          ),
          child: Row(
            children: [
              for (final a in widget.agents)
                SizedBox(
                  width: agentColW,
                  child: Container(
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      border: Border(
                        left: BorderSide(
                          color: c.divider.withValues(alpha: 0.6),
                        ),
                      ),
                    ),
                    child: () {
                      final cell = _resolveSkillCell(s, a.clientId);
                      return _MatrixCheckboxCell(
                        checked: cell.enabled,
                        isOverride: cell.isOverride,
                        interactive: widget.desktopEdit,
                        tooltip: cell.isOverride
                            ? '单机覆写生效中（点击切换，右键/长按恢复全局）'
                            : (cell.enabled
                                ? '已装配（点击关闭）'
                                : '未装配（点击启用）'),
                        onTap: () => unawaited(_toggleSkillCell(s, a, cell)),
                        onResetOverride: cell.isOverride
                            ? () => unawaited(_resetSkillOverride(s, a))
                            : null,
                      );
                    }(),
                  ),
                ),
            ],
          ),
        );
    }
  }
}

class _MatrixCheckboxCell extends StatelessWidget {
  const _MatrixCheckboxCell({
    required this.checked,
    required this.isOverride,
    required this.interactive,
    required this.tooltip,
    required this.onTap,
    this.onResetOverride,
  });

  final bool checked;
  final bool isOverride;
  final bool interactive;
  final String tooltip;
  final VoidCallback onTap;
  final VoidCallback? onResetOverride;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final borderColor = isOverride
        ? c.primary
        : (checked ? c.done : c.border);
    final fillColor = checked ? c.done : c.scaffold;

    Widget box = Stack(
      clipBehavior: Clip.none,
      children: [
        AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          width: 18,
          height: 18,
          decoration: BoxDecoration(
            color: fillColor,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: borderColor,
              width: isOverride ? 1.8 : 1.5,
            ),
            boxShadow: isOverride
                ? [
                    BoxShadow(
                      color: c.primary.withValues(alpha: 0.32),
                      blurRadius: 0,
                      spreadRadius: 2,
                    ),
                  ]
                : null,
          ),
          child: checked
              ? Icon(
                  Icons.check_rounded,
                  size: 13,
                  color: c.isDark ? c.canvas : Colors.white,
                )
              : null,
        ),
        if (isOverride)
          Positioned(
            top: -3,
            right: -3,
            child: Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: c.primary,
                border: Border.all(color: c.card, width: 1),
              ),
            ),
          ),
      ],
    );

    if (!interactive) {
      return Tooltip(
        message: tooltip,
        child: Opacity(opacity: 0.72, child: box),
      );
    }

    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 300),
      child: GestureDetector(
        onTap: onTap,
        onSecondaryTap: onResetOverride,
        onLongPress: onResetOverride,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: box,
          ),
        ),
      ),
    );
  }
}

class _CompactSegBar<T> extends StatelessWidget {
  const _CompactSegBar({
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final T value;
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(color: c.hairline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (opt, label) in options)
            Material(
              color: value == opt ? c.surfaceSubtle : Colors.transparent,
              borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
              child: InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
                onTap: () => onChanged(opt),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight:
                          value == opt ? FontWeight.w600 : FontWeight.w500,
                      color: value == opt ? c.textPrimary : c.textSecondary,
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

class _TinyPill extends StatelessWidget {
  const _TinyPill({
    required this.label,
    required this.color,
    required this.soft,
  });

  final String label;
  final Color color;
  final Color soft;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: soft,
        borderRadius: BorderRadius.circular(QingyaRadius.xs),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
