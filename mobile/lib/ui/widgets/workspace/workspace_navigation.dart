import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/mcp_service_catalog.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';
import '../mcp/mcp_common_widgets.dart';
import '../skills/skill_common_widgets.dart';

/// 工作区全局作用域标识：表示「全部设备」（编辑全局基线）。
const String kWorkspaceScopeAll = 'all';

/// 工作区（代理装配 / MCP 服务 / SKILL 库 / 项目覆写）共用的顶部设备作用域。
/// 值为 [kWorkspaceScopeAll] 表示全局编排模式；其余值表示单机聚焦模式。
final workspaceScopeMachineIdProvider =
    StateProvider<String>((ref) => kWorkspaceScopeAll);

/// 同步更新工作区（代理 / 项目 / 网关 / 技能）共用的当前选中设备 ID。
void syncWorkspaceMachineSelection(WidgetRef ref, String? machineId) {
  final mid = (machineId ?? '').trim();
  if (mid.isEmpty) return;
  if (mid == kWorkspaceScopeAll) {
    ref.read(workspaceScopeMachineIdProvider.notifier).state =
        kWorkspaceScopeAll;
    return;
  }
  ref.read(workspaceScopeMachineIdProvider.notifier).state = mid;
  ref.read(mcpSelectedMachineIdProvider.notifier).state = mid;
  ref.read(skillSelectedMachineIdProvider.notifier).state = mid;
}

/// 统一跳转到共用「代理」页（桌面切入 `/agents`，手机推入 `/mobile-agents`）。
void navigateToAgents(
  BuildContext context,
  WidgetRef ref, {
  String? machineId,
}) {
  syncWorkspaceMachineSelection(ref, machineId);
  final router = GoRouter.maybeOf(context);
  if (router == null) return;
  final mid = (machineId ?? '').trim();
  final q = mid.isNotEmpty ? '?machine=${Uri.encodeQueryComponent(mid)}' : '';
  if (isWideLayout(context)) {
    router.go('/agents$q');
  } else {
    router.push('/mobile-agents$q');
  }
}

/// 统一跳转到共用「项目」页（桌面切入 `/projects`，手机推入 `/mobile-projects`）。
void navigateToProjects(
  BuildContext context,
  WidgetRef ref, {
  String? machineId,
}) {
  syncWorkspaceMachineSelection(ref, machineId);
  final router = GoRouter.maybeOf(context);
  if (router == null) return;
  final mid = (machineId ?? '').trim();
  final q = mid.isNotEmpty ? '?machine=${Uri.encodeQueryComponent(mid)}' : '';
  if (isWideLayout(context)) {
    router.go('/projects$q');
  } else {
    router.push('/mobile-projects$q');
  }
}

/// 将 MCP 客户端标识或技能代理标识规范为统一的 canonical clientId，便于两侧聚合对齐。
String normalizeWorkspaceClientId(String raw) {
  final s = raw.trim().toLowerCase();
  if (s.isEmpty) return '';
  return switch (s) {
    'claude' || 'claude_code' || 'claude code' => 'claude-code',
    'antigravity-app' ||
    'antigravity-agent' ||
    'antigravity-cli' ||
    'agy' =>
      'antigravity',
    'gemini' || 'gemini_cli' || 'gemini cli' => 'gemini-cli',
    'kiro' || 'kiro_cli' || 'kiro cli' => 'kiro-cli',
    'kimi-cli' || 'kimi_cli' || 'kimi cli' => 'kimi',
    'vs code' || 'vs-code' => 'vscode',
    'github-copilot' || 'copilot' => 'github-copilot',
    _ => s,
  };
}

/// 共用工作区设备视图项：把监控中心、MCP 网关和技能管理三处的设备信息合并到同一身份下。
class WorkspaceMachineItem {
  const WorkspaceMachineItem({
    required this.machineId,
    required this.displayName,
    required this.online,
    this.mcpMachine,
    this.skillMachine,
  });

  final String machineId;
  final String displayName;
  final bool online;
  final MCPMachineOverviewItem? mcpMachine;
  final SkillMachineStatus? skillMachine;

  MCPMachineOverviewItem toMcpOverviewFallback() {
    if (mcpMachine != null) return mcpMachine!;
    return MCPMachineOverviewItem(
      machineId: machineId,
      machineName: displayName,
      online: online,
      summary: const MCPMachineSummary(),
    );
  }

  SkillMachineStatus toSkillStatusFallback() {
    if (skillMachine != null) return skillMachine!;
    return SkillMachineStatus(
      machineId: machineId,
      machineName: displayName,
      online: online,
      syncState: kSkillSyncStateSynced,
    );
  }
}

/// 聚合所有已知设备，供共用「代理」页和「项目」页顶栏设备切换器使用。
/// 当监控中心已提供权威设备列表（[statusMachines] 非空或 [restrictToStatusMachines] 为真）时，自动剔除已从设备页删除的设备。
List<WorkspaceMachineItem> collectWorkspaceMachines({
  required List<Machine> statusMachines,
  required McpGatewayState mcpState,
  required SkillState skillState,
  bool restrictToStatusMachines = false,
  bool filterByStatusMachines = true,
}) {
  final allowedIds = (filterByStatusMachines &&
          (restrictToStatusMachines || statusMachines.isNotEmpty))
      ? {for (final m in statusMachines) m.machineId}
      : null;
  final mcpList = collectKnownMcpMachines(
    mcpState,
    allowedMachineIds: allowedIds,
  );
  final skillList = collectKnownSkillMachines(
    skillState,
    statusMachines,
    restrictToStatusMachines: allowedIds != null,
    filterByStatusMachines: filterByStatusMachines,
  );

  final mcpById = <String, MCPMachineOverviewItem>{
    for (final m in mcpList) m.machineId: m,
  };
  final skillById = <String, SkillMachineStatus>{
    for (final m in skillList) m.machineId: m,
  };
  final statusById = <String, Machine>{
    for (final m in statusMachines) m.machineId: m,
  };

  final allIds = <String>{
    ...mcpById.keys,
    ...skillById.keys,
    ...statusById.keys,
  };

  final out = <WorkspaceMachineItem>[];
  for (final id in allIds) {
    final mcp = mcpById[id];
    final skill = skillById[id];
    final status = statusById[id];
    final name = [
      status?.machineName ?? '',
      mcp?.machineName ?? '',
      skill?.displayName ?? '',
      id,
    ].firstWhere((s) => s.trim().isNotEmpty, orElse: () => id);
    final online = (status?.online ?? false) ||
        (mcp?.online ?? false) ||
        (skill?.online ?? false);
    out.add(
      WorkspaceMachineItem(
        machineId: id,
        displayName: name,
        online: online,
        mcpMachine: mcp,
        skillMachine: skill,
      ),
    );
  }

  out.sort((a, b) {
    if (a.online != b.online) return a.online ? -1 : 1;
    // 优先排同时存在网关与技能信息的设备
    final aRich = (a.mcpMachine != null ? 1 : 0) + (a.skillMachine != null ? 1 : 0);
    final bRich = (b.mcpMachine != null ? 1 : 0) + (b.skillMachine != null ? 1 : 0);
    if (aRich != bRich) return bRich.compareTo(aRich);
    return a.displayName.compareTo(b.displayName);
  });
  return out;
}

/// 按本地模式锁定 > 显式选中 ID > 在线首台设备解析当前聚焦设备。
WorkspaceMachineItem? resolveWorkspaceMachine(
  List<WorkspaceMachineItem> machines, {
  String? selectedMcpId,
  String? selectedSkillId,
  required ActiveConnection connection,
}) {
  if (machines.isEmpty) return null;
  if (connection.isLocalMode && connection.localMachineId.trim().isNotEmpty) {
    final localId = connection.localMachineId.trim();
    for (final m in machines) {
      if (m.machineId == localId) return m;
    }
  }
  for (final candidate in [selectedMcpId, selectedSkillId]) {
    final trimmed = (candidate ?? '').trim();
    if (trimmed.isEmpty) continue;
    for (final m in machines) {
      if (m.machineId == trimmed) return m;
    }
  }
  return machines.where((m) => m.online).firstOrNull ?? machines.first;
}

/// 设备详情页中的工作区（代理与项目）直达入口卡片。
class DeviceWorkspaceCard extends ConsumerWidget {
  const DeviceWorkspaceCard({
    super.key,
    required this.machine,
  });

  final Machine machine;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final skillState = ref.watch(skillRepositoryProvider);
    final mid = machine.machineId;

    final agentCount = skillState.settings.hasWorkspaceAgentsRecord(mid)
        ? skillState.settings.workspaceAgentsFor(mid).length
        : skillState.settings.managedClientsFor(mid).length;
    final projectCount = mcpState.config?.projects.length ?? 0;

    return DashboardCard(
      title: '工作区',
      subtitle: '统一查看该设备关联的编码代理与隔离项目',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          McpSoftActionButton(
            label: agentCount > 0 ? '代理装配 ($agentCount) ›' : '代理装配 ›',
            icon: Icons.grid_view_outlined,
            compact: true,
            onTap: () {
              QingyaDrawerStack.maybeOf(context)?.closeAll();
              navigateToAgents(context, ref, machineId: mid);
            },
          ),
          McpSoftActionButton(
            label: projectCount > 0 ? '项目覆写 ($projectCount) ›' : '项目覆写 ›',
            icon: Icons.folder_outlined,
            compact: true,
            onTap: () {
              QingyaDrawerStack.maybeOf(context)?.closeAll();
              navigateToProjects(context, ref, machineId: mid);
            },
          ),
          Text(
            '双端同步展示网关与技能接管状态',
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ],
      ),
    );
  }
}
