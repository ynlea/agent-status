import 'package:flutter/material.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import 'workspace_navigation.dart';

/// 格式化紧凑词元数值（如 `480`、`1.2k`）。
String formatWorkspaceTokens(int tokens) {
  if (tokens <= 0) return '0';
  if (tokens >= 1000) {
    return '${(tokens / 1000).toStringAsFixed(tokens >= 10000 ? 0 : 1)}k';
  }
  return '$tokens';
}

/// 统计指定设备上的全局能力差异覆写数（MCP 代理可见性覆写 + SKILL 单机分配覆写）。
int countWorkspaceDeviceOverrides(
  String machineId,
  McpGatewayState mcpState,
  SkillState skillState,
) {
  final mid = machineId.trim();
  if (mid.isEmpty || mid == kWorkspaceScopeAll) return 0;
  var count = 0;
  final ov = mcpState.detailFor(mid)?.override ??
      mcpState.config?.overrideFor(mid);
  if (ov != null) {
    for (final upOv in ov.upstreamOverrides.values) {
      count += upOv.agentOverrides.length;
    }
  }
  for (final a in skillState.assignments) {
    if (normalizeSkillAssignmentScope(a.scope) != kSkillScopeGlobal) continue;
    if (a.machineId.trim() == mid) {
      count++;
    }
  }
  return count;
}

/// 统计全部已知设备的差异覆写总数。
int countAllWorkspaceDeviceOverrides(
  List<WorkspaceMachineItem> machines,
  McpGatewayState mcpState,
  SkillState skillState,
) {
  var total = 0;
  for (final m in machines) {
    total += countWorkspaceDeviceOverrides(m.machineId, mcpState, skillState);
  }
  return total;
}

/// 顶栏全局设备作用域条（替代各页右上角分散下拉框）：
/// - 全部设备：编辑全局基线（MCP 全局 `agents` 与 SKILL `*` 分配）
/// - 指定设备：进入单机聚焦模式，勾选修改仅生成该设备差异覆写
class WorkspaceFleetScopeBar extends StatelessWidget {
  const WorkspaceFleetScopeBar({
    super.key,
    required this.machines,
    required this.selectedScopeId,
    required this.onSelectScope,
    required this.mcpState,
    required this.skillState,
    this.includeAll = true,
  });

  final List<WorkspaceMachineItem> machines;
  final String selectedScopeId;
  final ValueChanged<String> onSelectScope;
  final McpGatewayState mcpState;
  final SkillState skillState;
  final bool includeAll;

  @override
  Widget build(BuildContext context) {
    if (machines.isEmpty) return const SizedBox.shrink();
    final c = context.qingya;
    final onlineCount = machines.where((m) => m.online).length;
    final isAll = selectedScopeId.isEmpty ||
        selectedScopeId == kWorkspaceScopeAll;

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline, width: 1),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (includeAll) ...[
              _ScopePill(
                selected: isAll,
                accentColor: c.primary,
                accentSoft: c.primarySoft,
                leading: Icon(
                  Icons.auto_awesome_rounded,
                  size: 13,
                  color: isAll ? c.primary : c.textTertiary,
                ),
                label: '全部设备',
                badge: '($onlineCount/${machines.length})',
                onTap: () => onSelectScope(kWorkspaceScopeAll),
              ),
              Container(
                width: 1,
                height: 14,
                margin: const EdgeInsets.symmetric(horizontal: 4),
                color: c.divider,
              ),
            ],
            for (final m in machines) ...[
              _buildDevicePill(c, m),
              if (m != machines.last) const SizedBox(width: 2),
            ],
          ],
        ),
      ),
      ),
    );
  }

  Widget _buildDevicePill(QingyaPalette c, WorkspaceMachineItem m) {
    final isSelected = selectedScopeId == m.machineId;
    final ovCount = countWorkspaceDeviceOverrides(
      m.machineId,
      mcpState,
      skillState,
    );
    return _ScopePill(
      selected: isSelected,
      accentColor: c.primary,
      accentSoft: c.primarySoft,
      leading: Container(
        width: 6,
        height: 6,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: m.online ? c.done : c.offline,
        ),
      ),
      label: m.displayName,
      badge: ovCount > 0 ? '$ovCount' : null,
      badgeAccent: true,
      onTap: () => onSelectScope(m.machineId),
    );
  }
}

class _ScopePill extends StatelessWidget {
  const _ScopePill({
    required this.selected,
    required this.accentColor,
    required this.accentSoft,
    required this.leading,
    required this.label,
    this.badge,
    this.badgeAccent = false,
    required this.onTap,
  });

  final bool selected;
  final Color accentColor;
  final Color accentSoft;
  final Widget leading;
  final String label;
  final String? badge;
  final bool badgeAccent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: selected ? accentSoft : Colors.transparent,
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        hoverColor: selected ? accentSoft : c.surfaceHover,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            border: Border.all(
              color: selected
                  ? accentColor.withValues(alpha: c.isDark ? 0.42 : 0.32)
                  : Colors.transparent,
              width: 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              leading,
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? accentColor : c.textSecondary,
                ),
              ),
              if (badge != null && badge!.isNotEmpty) ...[
                const SizedBox(width: 5),
                if (badgeAccent)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 0.5,
                    ),
                    decoration: BoxDecoration(
                      color: c.primarySoft,
                      borderRadius: BorderRadius.circular(QingyaRadius.xs),
                    ),
                    child: Text(
                      badge!,
                      style: qingyaMonoStyle(
                        size: 10,
                        weight: FontWeight.w600,
                        color: c.primary,
                      ),
                    ),
                  )
                else
                  Text(
                    badge!,
                    style: qingyaMonoStyle(
                      size: 10.5,
                      weight: FontWeight.w500,
                      color: selected
                          ? accentColor.withValues(alpha: 0.85)
                          : c.textTertiary,
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 单机聚焦提醒条：顶部 2px 渐变提示线 + 柔和提示栏，明确当前修改仅作用于该设备。
class WorkspaceFocusBanner extends StatelessWidget {
  const WorkspaceFocusBanner({
    super.key,
    required this.machine,
    required this.overrideCount,
    required this.onReturnGlobal,
    this.subtitle = '当前勾选修改将写入本机差异覆写，不影响全局基线',
  });

  final WorkspaceMachineItem machine;
  final int overrideCount;
  final VoidCallback onReturnGlobal;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final mcp = machine.mcpMachine;
    final listenAddr = mcp?.summary.listenAddr.trim() ?? '';
    final port = listenAddr.contains(':')
        ? ':${listenAddr.split(':').last}'
        : '';
    final version = (mcp != null && mcp.summary.configVersion > 0)
        ? 'v${mcp.summary.configVersion}'
        : (machine.skillMachine != null &&
                machine.skillMachine!.configVersion > 0)
            ? 'v${machine.skillMachine!.configVersion}'
            : '';

    final metaParts = <String>[
      if (port.isNotEmpty) '网关 $port',
      if (version.isNotEmpty) '同步 $version',
      machine.online ? '在线' : '离线',
      if (overrideCount > 0) '$overrideCount 项覆写',
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          height: 2,
          width: double.infinity,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [c.working, c.primary, c.working],
            ),
          ),
        ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
          decoration: BoxDecoration(
            color: c.workingSoft,
            border: Border(
              bottom: BorderSide(
                color: c.working.withValues(alpha: c.isDark ? 0.25 : 0.20),
              ),
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: machine.online ? c.done : c.offline,
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '单机聚焦：${machine.displayName}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    if (metaParts.isNotEmpty)
                      Text(
                        metaParts.join(' · '),
                        style: qingyaMonoStyle(
                          size: 11,
                          weight: FontWeight.w500,
                          color: c.working,
                        ),
                      ),
                    Text(
                      '— $subtitle',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Material(
                color: c.card.withValues(alpha: c.isDark ? 0.55 : 0.85),
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                child: InkWell(
                  borderRadius: BorderRadius.circular(QingyaRadius.sm),
                  onTap: onReturnGlobal,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      border: Border.all(
                        color: c.working.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Text(
                      '返回全局编排',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: c.working,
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
  }
}

/// 单个设备在全网圆点矩阵中的状态项。
class WorkspaceFleetDotItem {
  const WorkspaceFleetDotItem({
    required this.machineId,
    required this.machineName,
    required this.statusLabel,
    required this.color,
    this.hollow = false,
  });

  final String machineId;
  final String machineName;
  final String statusLabel;
  final Color color;
  final bool hollow;
}

/// 全网节点态圆点组：直观呈现某项 MCP 服务或 SKILL 在各台设备上的健康/同步状态。
class WorkspaceFleetDots extends StatelessWidget {
  const WorkspaceFleetDots({
    super.key,
    required this.items,
  });

  final List<WorkspaceFleetDotItem> items;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final tooltipText = items
        .map((e) => '${e.machineName}：${e.statusLabel}')
        .join('\n');

    return Tooltip(
      message: tooltipText,
      waitDuration: const Duration(milliseconds: 200),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < items.length; i++) ...[
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: items[i].hollow ? Colors.transparent : items[i].color,
                border: Border.all(
                  color: items[i].color,
                  width: items[i].hollow ? 1.5 : 0,
                ),
              ),
            ),
            if (i != items.length - 1) const SizedBox(width: 4),
          ],
        ],
      ),
    );
  }
}

/// 生成某项 MCP 服务在各设备上的圆点状态。
List<WorkspaceFleetDotItem> buildMcpFleetDots({
  required QingyaPalette c,
  required List<WorkspaceMachineItem> machines,
  required McpGatewayState mcpState,
  required String serviceId,
}) {
  final out = <WorkspaceFleetDotItem>[];
  for (final m in machines) {
    if (!m.online) {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '设备离线',
          color: c.offline,
          hollow: true,
        ),
      );
      continue;
    }
    final detail = mcpState.detailFor(m.machineId);
    MCPUpstreamRuntime? rt;
    for (final u in detail?.upstreams ?? const <MCPUpstreamRuntime>[]) {
      if (u.serviceId == serviceId) {
        rt = u;
        break;
      }
    }
    if (rt == null) {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '待加载状态',
          color: c.textTertiary,
          hollow: true,
        ),
      );
      continue;
    }
    final st = rt.status.toLowerCase();
    final hl = rt.health.toLowerCase();
    final lifecycle = rt.lifecycle.state.toLowerCase();
    if (!rt.enabled) {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '已停用',
          color: c.offline,
          hollow: true,
        ),
      );
    } else if (hl == 'error' ||
        hl == 'unhealthy' ||
        st == 'error' ||
        rt.lastError.trim().isNotEmpty) {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '故障',
          color: c.confirm,
        ),
      );
    } else if (lifecycle == kMCPLifecycleSleeping || st == 'sleeping') {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '已休眠',
          color: c.working,
        ),
      );
    } else {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '运行就绪',
          color: c.done,
        ),
      );
    }
  }
  return out;
}

/// 生成某项 SKILL 在各设备上的圆点状态。
List<WorkspaceFleetDotItem> buildSkillFleetDots({
  required QingyaPalette c,
  required List<WorkspaceMachineItem> machines,
  required SkillState skillState,
  required SkillRecord skill,
}) {
  final out = <WorkspaceFleetDotItem>[];
  for (final m in machines) {
    if (!m.online) {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '设备离线',
          color: c.offline,
          hollow: true,
        ),
      );
      continue;
    }
    final hasConflict =
        skillState.conflictsForSkill(skill, machineId: m.machineId).isNotEmpty;
    if (hasConflict) {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '存在冲突',
          color: c.confirm,
        ),
      );
      continue;
    }
    final sm = m.skillMachine;
    if (sm != null && sm.isPending) {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '待同步',
          color: c.working,
        ),
      );
    } else if (!skill.enabled) {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '已停用',
          color: c.offline,
          hollow: true,
        ),
      );
    } else {
      out.add(
        WorkspaceFleetDotItem(
          machineId: m.machineId,
          machineName: m.displayName,
          statusLabel: '已同步',
          color: c.done,
        ),
      );
    }
  }
  return out;
}
