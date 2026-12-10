import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/models/skill_models.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/repo/mcp_repository.dart';
import '../../data/repo/skill_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../domain/mcp_models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/agent_icon.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/desktop_only_hint_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/header_device_menu.dart';
import '../widgets/common/qingya_form_widgets.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/empty_state.dart';
import '../widgets/mcp/mcp_client_dialogs.dart';
import '../widgets/mcp/mcp_common_widgets.dart';
import '../widgets/skills/skills_agents_tab.dart';
import '../widgets/workspace/workspace_navigation.dart';

/// 弹出统一的「添加编码代理」面板（一步勾选代理并内联选择是否启用网关与技能同步）。
Future<bool?> showAddWorkspaceAgentSheet(
  BuildContext context, {
  required String machineId,
  required String machineName,
  bool machineOnline = true,
  List<MCPEntryToken> tokens = const [],
  String defaultServerKey = kMCPDefaultServerKey,
  List<String> currentVisibleIds = const [],
}) {
  return showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 660,
    mobileHeightFactor: 0.88,
    expandMobileHeight: true,
    builder: (_) => _AddWorkspaceAgentSheet(
      machineId: machineId,
      machineName: machineName,
      machineOnline: machineOnline,
      tokens: tokens,
      defaultServerKey: defaultServerKey,
      currentVisibleIds: currentVisibleIds,
    ),
  );
}

/// 弹出统一的「历史快照」面板（合并网关配置快照与技能目录快照，支持按代理过滤）。
Future<void> showWorkspaceSnapshotsSheet(
  BuildContext context, {
  required String machineId,
  required String machineName,
  String? filterClientId,
  String? filterClientName,
  int initialTab = 0,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 680,
    mobileHeightFactor: 0.88,
    expandMobileHeight: true,
    builder: (_) => _WorkspaceSnapshotsSheet(
      machineId: machineId,
      machineName: machineName,
      filterClientId: filterClientId,
      filterClientName: filterClientName,
      initialTab: initialTab,
    ),
  );
}

/// 工作区「代理」页面：
/// - 卡片存在性与能力开关完全解耦：手动添加的代理常驻展示，双开关全关也不会使卡片消失
/// - 网关与技能独立一键直切：开启/关闭自动生成快照，无二次确认打断
/// - 卡片严格等高极简：路径、分发策略、网关高级配置与移除代理统一归入右侧详情抽屉
class AgentsPage extends ConsumerStatefulWidget {
  const AgentsPage({
    super.key,
    this.initialMachineId,
    this.managedByShell = false,
  });

  final String? initialMachineId;
  final bool managedByShell;

  @override
  ConsumerState<AgentsPage> createState() => _AgentsPageState();
}

enum _AgentQuickFilter { all, live, withSkills }

class _AgentsPageState extends ConsumerState<AgentsPage> {
  final _scrollCtrl = QingyaScrollController();
  String _hydratedMachineId = '';
  _AgentQuickFilter _filter = _AgentQuickFilter.all;
  final Set<String> _togglingMcpIds = <String>{};
  final Set<String> _togglingSkillIds = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final initMid = widget.initialMachineId?.trim();
      if (initMid != null && initMid.isNotEmpty) {
        syncWorkspaceMachineSelection(ref, initMid);
      }
      unawaited(
        ref.read(mcpGatewayRepositoryProvider.notifier).ensureInitialized(),
      );
      unawaited(ref.read(skillRepositoryProvider.notifier).ensureInitialized());
    });
  }

  @override
  void didUpdateWidget(covariant AgentsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextMid = widget.initialMachineId?.trim();
    if (nextMid != null &&
        nextMid.isNotEmpty &&
        nextMid != oldWidget.initialMachineId?.trim()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        syncWorkspaceMachineSelection(ref, nextMid);
      });
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshAll(WorkspaceMachineItem? machine) async {
    final mcpRepo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final skillRepo = ref.read(skillRepositoryProvider.notifier);
    await Future.wait<void>([
      mcpRepo.refreshAll(),
      skillRepo.refreshAll(),
    ]);
    if (machine != null) {
      await mcpRepo.loadMachineDetail(machine.machineId, silent: true);
    }
  }

  Future<void> _toggleMcpCapability({
    required WorkspaceMachineItem machine,
    required _UnifiedAgentEntry entry,
    required bool enable,
    required String defaultServerKey,
    required List<String> currentVisibleIds,
  }) async {
    final mcp = entry.mcpClient;
    if (mcp == null || _togglingMcpIds.contains(entry.clientId)) return;

    setState(() => _togglingMcpIds.add(entry.clientId));
    try {
      // 确保当前可见代理列表已写入 workspace_agents，关闭网关开关后卡片依然常驻。
      final skillSettings = ref.read(skillRepositoryProvider).settings;
      if (!skillSettings.hasWorkspaceAgentsRecord(machine.machineId)) {
        await ref
            .read(skillRepositoryProvider.notifier)
            .addWorkspaceAgents(
              machine.machineId,
              [entry.clientId],
              seedVisibleIds: currentVisibleIds,
            );
      }

      final mcpRepo = ref.read(mcpGatewayRepositoryProvider.notifier);
      if (enable) {
        final serverKey = mcp.serverKey.isNotEmpty
            ? mcp.serverKey
            : (defaultServerKey.isNotEmpty
                ? defaultServerKey
                : kMCPDefaultServerKey);
        final res = await mcpRepo.applyClient(
          machineId: machine.machineId,
          clientId: mcp.client,
          targetPath: mcp.defaultPath,
          serverKey: serverKey,
        );
        if (!mounted) return;
        if (res != null && res.ok) {
          _showNotice('已开启 ${entry.displayName} 网关接入（原配置已备份）');
        }
      } else {
        final res = await mcpRepo.unapplyClient(
          machineId: machine.machineId,
          clientId: mcp.client,
          targetPath: mcp.defaultPath,
          serverKey: mcp.serverKey,
        );
        if (!mounted) return;
        if (res != null && res.ok) {
          _showNotice('已关闭 ${entry.displayName} 网关接入（原配置已备份）');
        }
      }
    } catch (e) {
      if (mounted) _showNotice('网关状态更新失败：$e');
    } finally {
      if (mounted) {
        setState(() => _togglingMcpIds.remove(entry.clientId));
      }
    }
  }

  Future<void> _toggleSkillCapability({
    required WorkspaceMachineItem machine,
    required _UnifiedAgentEntry entry,
    required bool enable,
    required List<String> currentVisibleIds,
  }) async {
    if (!entry.supportsSkill || _togglingSkillIds.contains(entry.clientId)) {
      return;
    }
    setState(() => _togglingSkillIds.add(entry.clientId));
    try {
      final skillRepo = ref.read(skillRepositoryProvider.notifier);
      final bool ok;
      if (enable) {
        ok = await skillRepo.addManagedClients(
          machine.machineId,
          [entry.clientId],
          seedVisibleIds: currentVisibleIds,
        );
        if (mounted && ok) {
          _showNotice('已开启 ${entry.displayName} 技能目录同步');
        }
      } else {
        ok = await skillRepo.removeManagedClient(
          machine.machineId,
          entry.clientId,
          seedVisibleIds: currentVisibleIds,
        );
        if (mounted && ok) {
          _showNotice('已关闭 ${entry.displayName} 技能同步（受管文件已备份清理）');
        }
      }
    } finally {
      if (mounted) {
        setState(() => _togglingSkillIds.remove(entry.clientId));
      }
    }
  }

  void _showNotice(String text) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _openAgentDetailDrawer({
    required WorkspaceMachineItem machine,
    required _UnifiedAgentEntry entry,
    required List<MCPEntryToken> tokens,
    required String defaultServerKey,
    required List<String> currentVisibleIds,
  }) {
    return showMcpDetailPanel<void>(
      context,
      title: entry.displayName,
      drawerWidth: 620,
      child: _AgentDetailDrawer(
        machineId: machine.machineId,
        machineName: machine.displayName,
        machineOnline: machine.online,
        clientId: entry.clientId,
        initialEntry: entry,
        tokens: tokens,
        defaultServerKey: defaultServerKey,
        seedVisibleIds: currentVisibleIds,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.managedByShell) {
      return ShellFreezeConsumer(builder: _buildContent);
    }
    return _buildContent(context, ref);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final desktopEdit = isMcpDesktopEditMode(context);
    final conn = ref.watch(activeConnectionProvider);
    final isLocalMode = conn.isLocalMode;
    final statusSnap = ref.watch(statusRepositoryProvider);
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final skillState = ref.watch(skillRepositoryProvider);
    final selectedMcpId = ref.watch(mcpSelectedMachineIdProvider);
    final selectedSkillId = ref.watch(skillSelectedMachineIdProvider);

    final machines = collectWorkspaceMachines(
      statusMachines: statusSnap.machines,
      mcpState: mcpState,
      skillState: skillState,
    );
    final selected = resolveWorkspaceMachine(
      machines,
      selectedMcpId: selectedMcpId,
      selectedSkillId: selectedSkillId,
      connection: conn,
    );

    if (selected != null &&
        !mcpState.machineDetails.containsKey(selected.machineId) &&
        _hydratedMachineId != selected.machineId) {
      _hydratedMachineId = selected.machineId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(
          ref
              .read(mcpGatewayRepositoryProvider.notifier)
              .loadMachineDetail(selected.machineId, silent: true),
        );
      });
    }

    final busy = mcpState.busyHint != null || skillState.busyHint != null;
    final busyHint = mcpState.busyHint ?? skillState.busyHint;
    final loading =
        (!mcpState.initialized && mcpState.loading) &&
        (!skillState.initialized && skillState.loading);

    final mcpDetail =
        selected != null ? mcpState.detailFor(selected.machineId) : null;
    final mcpScan =
        selected != null ? mcpState.scanResults[selected.machineId] : null;
    final mcpClients = _mergeMcpClientStatuses(
      detailStatuses: mcpDetail?.clientStatuses ?? const [],
      scanStatuses: mcpScan?.clients ?? const [],
    );
    final tokens = mcpState.config?.entryTokens ?? const <MCPEntryToken>[];
    final defaultServerKey = mcpDetail?.override.serverKey.isNotEmpty == true
        ? mcpDetail!.override.serverKey
        : mcpState.settings.defaultServerKey;

    final liveClientKinds = <String>{
      for (final s in mcpDetail?.activeSessions ?? const <MCPActiveSession>[])
        if (s.clientKind.trim().isNotEmpty)
          normalizeWorkspaceClientId(s.clientKind),
    };

    final entries = selected == null
        ? const <_UnifiedAgentEntry>[]
        : _buildUnifiedAgents(
            machineId: selected.machineId,
            mcpClients: mcpClients,
            liveClientKinds: liveClientKinds,
            skillState: skillState,
            skillMachine: selected.skillMachine,
          );
    final currentVisibleIds = [for (final e in entries) e.clientId];

    final mcpConfiguredCount =
        entries.where((e) => e.mcpClient?.configured == true).length;
    final liveAgentCount = entries.where((e) => e.liveMcpConnected).length;
    final totalSyncedSkills = entries.fold<int>(
      0,
      (sum, e) => sum + (e.skillManaged ? e.totalSkillManaged : 0),
    );
    final filteredEntries = switch (_filter) {
      _AgentQuickFilter.all => entries,
      _AgentQuickFilter.live =>
        entries.where((e) => e.liveMcpConnected).toList(),
      _AgentQuickFilter.withSkills =>
        entries.where((e) => e.skillManaged && e.totalSkillManaged > 0).toList(),
    };

    final deviceMenu = (!isLocalMode && selected != null && machines.isNotEmpty)
        ? QingyaHeaderDeviceMenu(
            items: [
              for (final m in machines)
                QingyaHeaderDeviceItem(
                  id: m.machineId,
                  name: m.displayName,
                  online: m.online,
                  statusColor: !m.online
                      ? c.offline
                      : ((m.skillMachine?.hasConflicts ?? false)
                          ? c.confirm
                          : c.done),
                  subtitle: !m.online
                      ? '离线'
                      : [
                          if (m.mcpMachine?.summary.isRunning == true) '网关运行中',
                          if (m.skillMachine != null)
                            '${m.skillMachine!.managedSkillCount} 技能',
                        ].join(' · '),
                ),
            ],
            selectedId: selected.machineId,
            compact: !wide,
            onSelect: (mid) => syncWorkspaceMachineSelection(ref, mid),
          )
        : null;

    final listContent = SingleChildScrollView(
      controller: _scrollCtrl,
      physics: qingyaScrollPhysics(alwaysScrollable: true),
      padding: EdgeInsets.fromLTRB(
        qingyaHorizontalPadding(context),
        wide ? 16 : 12,
        qingyaHorizontalPadding(context),
        wide ? 40 : MediaQuery.paddingOf(context).bottom + 32,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          QingyaDisconnectBanner(
            connected: statusSnap.connected,
            error: mcpState.error ?? skillState.error,
            connection: conn,
            onRetry: () => unawaited(_refreshAll(selected)),
          ),
          if (!desktopEdit) ...[
            const QingyaDesktopOnlyHintCard(
              compact: true,
              title: '代理开关与配置请在桌面端操作',
              message: '手机端可浏览已添加代理的接入与同步状态；添加代理、开关网关与技能同步请在桌面端操作。',
            ),
            const SizedBox(height: 12),
          ],
          if (busyHint != null) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                border: Border.all(color: c.hairline),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: c.textSecondary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      busyHint,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: c.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          QingyaFadeThroughSwitcher(
            child: loading
                ? const KeyedSubtree(
                    key: ValueKey('agents-loading'),
                    child: QingyaListSkeleton(
                      itemCount: 4,
                      showMetricsStrip: false,
                    ),
                  )
                : selected == null
                    ? KeyedSubtree(
                        key: const ValueKey('agents-no-device'),
                        child: DashboardCard(
                          child: EmptyState(
                            compact: true,
                            icon: isLocalMode
                                ? Icons.computer_outlined
                                : Icons.devices_other_rounded,
                            title: isLocalMode ? '正在等待本机服务就绪' : '暂无可管理设备',
                            subtitle: isLocalMode
                                ? '本机服务启动后即可添加并管理编码代理。'
                                : '请先在设备页连接电脑后再管理编码代理。',
                          ),
                        ),
                      )
                    : Column(
                        key: ValueKey(
                          'agents-content-${selected.machineId}-${entries.isEmpty}',
                        ),
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // 无框轻芽工作区脉冲栏：左侧聚合脉冲指标，右侧按需筛选与路由规则入口。
                          _WorkspacePulseBar(
                            online: selected.online,
                            wide: wide,
                            desktopEdit: desktopEdit,
                            busy: busy,
                            totalAgents: entries.length,
                            liveAgents: liveAgentCount,
                            mcpConfiguredCount: mcpConfiguredCount,
                            totalSyncedSkills: totalSyncedSkills,
                            filter: _filter,
                            onFilterChanged: (next) =>
                                setState(() => _filter = next),
                            onOpenRules: () =>
                                unawaited(showMcpAgentRulesSheet(context)),
                            onOpenSnapshots: () => unawaited(
                              showWorkspaceSnapshotsSheet(
                                context,
                                machineId: selected.machineId,
                                machineName: selected.displayName,
                              ),
                            ),
                            onAddAgent: () => unawaited(
                              showAddWorkspaceAgentSheet(
                                context,
                                machineId: selected.machineId,
                                machineName: selected.displayName,
                                machineOnline: selected.online,
                                tokens: tokens,
                                defaultServerKey: defaultServerKey,
                                currentVisibleIds: currentVisibleIds,
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          if (entries.isEmpty)
                            DashboardCard(
                              child: EmptyState(
                                compact: true,
                                icon: Icons.add_circle_outline_rounded,
                                title: '尚未添加要管理的代理',
                                subtitle:
                                    '点击「添加代理」扫描本机已安装的编码代理，添加后可随时独立开关网关接入与技能同步。',
                                action: (desktopEdit && selected.online)
                                    ? McpSoftActionButton(
                                        label: '添加代理',
                                        icon: Icons.add_rounded,
                                        primary: true,
                                        compact: true,
                                        onTap: () => unawaited(
                                          showAddWorkspaceAgentSheet(
                                            context,
                                            machineId: selected.machineId,
                                            machineName: selected.displayName,
                                            machineOnline: selected.online,
                                            tokens: tokens,
                                            defaultServerKey: defaultServerKey,
                                            currentVisibleIds:
                                                currentVisibleIds,
                                          ),
                                        ),
                                      )
                                    : null,
                              ),
                            )
                          else if (filteredEntries.isEmpty)
                            DashboardCard(
                              child: EmptyState(
                                compact: true,
                                icon: Icons.filter_list_off_rounded,
                                title: _filter == _AgentQuickFilter.live
                                    ? '当前没有在线连接的代理'
                                    : '当前没有已同步技能的代理',
                                subtitle: '切换筛选查看全部工作区代理，或进入卡片详情配置同步。',
                                action: McpSoftActionButton(
                                  label: '查看全部',
                                  icon: Icons.grid_view_rounded,
                                  compact: true,
                                  onTap: () => setState(
                                    () => _filter = _AgentQuickFilter.all,
                                  ),
                                ),
                              ),
                            )
                          else
                            _UnifiedAgentCardGrid(
                              entries: filteredEntries,
                              desktopEdit: desktopEdit,
                              machineOnline: selected.online,
                              showAddGhostCard: desktopEdit &&
                                  selected.online &&
                                  !busy &&
                                  _filter == _AgentQuickFilter.all,
                              togglingMcpIds: _togglingMcpIds,
                              togglingSkillIds: _togglingSkillIds,
                              onAddAgent: () => unawaited(
                                showAddWorkspaceAgentSheet(
                                  context,
                                  machineId: selected.machineId,
                                  machineName: selected.displayName,
                                  machineOnline: selected.online,
                                  tokens: tokens,
                                  defaultServerKey: defaultServerKey,
                                  currentVisibleIds: currentVisibleIds,
                                ),
                              ),
                              onOpenDetail: (entry) => unawaited(
                                _openAgentDetailDrawer(
                                  machine: selected,
                                  entry: entry,
                                  tokens: tokens,
                                  defaultServerKey: defaultServerKey,
                                  currentVisibleIds: currentVisibleIds,
                                ),
                              ),
                              onToggleMcp: (entry, next) => unawaited(
                                _toggleMcpCapability(
                                  machine: selected,
                                  entry: entry,
                                  enable: next,
                                  defaultServerKey: defaultServerKey,
                                  currentVisibleIds: currentVisibleIds,
                                ),
                              ),
                              onToggleSkill: (entry, next) => unawaited(
                                _toggleSkillCapability(
                                  machine: selected,
                                  entry: entry,
                                  enable: next,
                                  currentVisibleIds: currentVisibleIds,
                                ),
                              ),
                            ),
                        ],
                      ),
          ),
        ],
      ),
    );

    final scrollBody = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
              child: listContent,
            ),
          )
        : QingyaRefreshIndicator(
            onRefresh: () => _refreshAll(selected),
            child: listContent,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '代理',
            loading: wide && (loading || busy),
            leading: (!wide && !widget.managedByShell)
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () {
                      if (context.canPop()) {
                        context.pop();
                      } else {
                        context.go('/devices');
                      }
                    },
                  )
                : null,
            actions: [
              if (wide && selected != null && selected.online) ...[
                if (desktopEdit)
                  QingyaHeaderActionPill(
                    label: '添加代理',
                    icon: Icons.add_rounded,
                    primary: true,
                    onTap: busy
                        ? null
                        : () => unawaited(
                              showAddWorkspaceAgentSheet(
                                context,
                                machineId: selected.machineId,
                                machineName: selected.displayName,
                                machineOnline: selected.online,
                                tokens: tokens,
                                defaultServerKey: defaultServerKey,
                                currentVisibleIds: currentVisibleIds,
                              ),
                            ),
                  ),
                QingyaHeaderActionPill(
                  label: '历史快照',
                  icon: Icons.history_rounded,
                  onTap: () => unawaited(
                    showWorkspaceSnapshotsSheet(
                      context,
                      machineId: selected.machineId,
                      machineName: selected.displayName,
                    ),
                  ),
                ),
              ],
              if (deviceMenu != null) deviceMenu,
              QingyaHeaderIconButton(
                icon: Icons.refresh_rounded,
                tooltip: '刷新状态',
                loading: loading || busy,
                onTap: () => unawaited(_refreshAll(selected)),
              ),
            ],
          ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}

/// 合并 detailStatuses 与 scanStatuses：
/// 以 detailStatuses 的最新 `configured` / `serverKey` 为准，同时补齐 scanStatuses 的候选路径信息。
List<MCPClientSetupStatus> _mergeMcpClientStatuses({
  required List<MCPClientSetupStatus> detailStatuses,
  required List<MCPClientSetupStatus> scanStatuses,
}) {
  if (detailStatuses.isEmpty) return scanStatuses;
  if (scanStatuses.isEmpty) return detailStatuses;

  final detailById = <String, MCPClientSetupStatus>{
    for (final st in detailStatuses)
      if (normalizeWorkspaceClientId(st.client).isNotEmpty)
        normalizeWorkspaceClientId(st.client): st,
  };

  final merged = <MCPClientSetupStatus>[];
  final seen = <String>{};
  for (final scan in scanStatuses) {
    final cid = normalizeWorkspaceClientId(scan.client);
    if (cid.isEmpty) continue;
    seen.add(cid);
    final det = detailById[cid];
    if (det == null) {
      merged.add(scan);
    } else {
      merged.add(
        scan.copyWith(
          installed: det.installed || scan.installed,
          fileExists: det.fileExists,
          configured: det.configured,
          serverKey: det.serverKey.isNotEmpty ? det.serverKey : scan.serverKey,
        ),
      );
    }
  }
  for (final det in detailStatuses) {
    final cid = normalizeWorkspaceClientId(det.client);
    if (cid.isNotEmpty && !seen.contains(cid)) {
      merged.add(det);
    }
  }
  return merged;
}

class _UnifiedAgentEntry {
  const _UnifiedAgentEntry({
    required this.clientId,
    required this.displayName,
    required this.skillManaged,
    required this.supportsSkill,
    required this.skillTargets,
    this.mcpClient,
    this.customClient,
    this.liveMcpConnected = false,
  });

  final String clientId;
  final String displayName;
  final bool skillManaged;
  final bool supportsSkill;
  final List<SkillClientStatus> skillTargets;
  final MCPClientSetupStatus? mcpClient;
  final SkillCustomClientConfig? customClient;
  final bool liveMcpConnected;

  int get totalSkillManaged =>
      skillTargets.fold<int>(0, (sum, t) => sum + t.managedCount);

  int get totalSkillUnmanaged =>
      skillTargets.fold<int>(0, (sum, t) => sum + t.unmanagedCount);

  int get totalSkillConflicts =>
      skillTargets.fold<int>(0, (sum, t) => sum + t.conflictCount);

  bool get allCrossBoundary =>
      skillTargets.isNotEmpty && skillTargets.every((t) => t.crossBoundary);

  bool get hasCrossBoundary => skillTargets.any((t) => t.crossBoundary);

  String get effectiveDeployMode {
    if (customClient != null && customClient!.deployMode.isNotEmpty) {
      return customClient!.deployMode;
    }
    for (final t in skillTargets) {
      if (!t.crossBoundary && t.effectiveDeployMode.isNotEmpty) {
        return t.effectiveDeployMode;
      }
    }
    return skillTargets.isNotEmpty
        ? skillTargets.first.effectiveDeployMode
        : kSkillDeployModeAuto;
  }
}

List<_UnifiedAgentEntry> _buildUnifiedAgents({
  required String machineId,
  required List<MCPClientSetupStatus> mcpClients,
  required Set<String> liveClientKinds,
  required SkillState skillState,
  required SkillMachineStatus? skillMachine,
}) {
  final settings = skillState.settings;
  final managedSkillIds = settings
      .managedClientsFor(machineId)
      .map(normalizeWorkspaceClientId)
      .where((id) => id.isNotEmpty && id != 'universal')
      .toSet();

  final customById = <String, SkillCustomClientConfig>{
    for (final c in settings.customClients)
      if (c.id.trim().isNotEmpty) normalizeWorkspaceClientId(c.id): c,
  };

  final mcpById = <String, MCPClientSetupStatus>{};
  for (final cl in mcpClients) {
    final cid = normalizeWorkspaceClientId(cl.client);
    if (cid.isEmpty) continue;
    mcpById[cid] = cl;
  }

  final skillById = <String, List<SkillClientStatus>>{};
  void addSkillTargets(
    List<SkillClientStatus> list, {
    required bool onlyIfEmpty,
  }) {
    for (final t in list) {
      if (t.environment == kSkillClientEnvProject) continue;
      final cid = normalizeWorkspaceClientId(t.clientId);
      if (cid.isEmpty || cid == 'universal') continue;
      if (onlyIfEmpty && skillById.containsKey(cid)) continue;
      final bucket = skillById.putIfAbsent(cid, () => <SkillClientStatus>[]);
      final dup = bucket.any(
        (e) =>
            e.skillsDir == t.skillsDir &&
            e.targetKey == t.targetKey &&
            e.environment == t.environment,
      );
      if (!dup) bucket.add(t);
    }
  }

  addSkillTargets(
    skillMachine?.clients ?? const <SkillClientStatus>[],
    onlyIfEmpty: false,
  );
  addSkillTargets(
    skillState.probedAgents[machineId]?.clients ?? const <SkillClientStatus>[],
    onlyIfEmpty: true,
  );

  // 已初始化过 workspace_agents 时完全以持久化列表为准（允许双开关全关仍常驻，允许主动清空）；
  // 未初始化的老环境自动兼容汇总已开启接管或在线连接的代理。
  final Set<String> visibleIds;
  if (settings.hasWorkspaceAgentsRecord(machineId)) {
    visibleIds = settings
        .workspaceAgentsFor(machineId)
        .map(normalizeWorkspaceClientId)
        .where((id) => id.isNotEmpty && id != 'universal')
        .toSet();
  } else {
    visibleIds = <String>{
      ...managedSkillIds,
      ...customById.keys,
      for (final e in mcpById.entries)
        if (e.value.configured || liveClientKinds.contains(e.key)) e.key,
    };
  }

  final out = <_UnifiedAgentEntry>[];
  for (final cid in visibleIds) {
    final mcp = mcpById[cid];
    final custom = customById[cid];
    var targets = skillById[cid] ?? const <SkillClientStatus>[];
    if (targets.isEmpty && custom != null && custom.globalPath.isNotEmpty) {
      targets = [
        SkillClientStatus(
          clientId: custom.id,
          displayName: custom.displayName,
          skillsDir: custom.globalPath,
          installed: true,
          managed: managedSkillIds.contains(cid),
          defaultDeployMode: custom.deployMode,
          effectiveDeployMode: custom.deployMode,
        ),
      ];
    }
    final skillManaged = managedSkillIds.contains(cid);
    final supportsSkill = custom != null ||
        skillManaged ||
        targets.isNotEmpty ||
        skillClientDisplayName(cid) != cid;
    final name = custom?.displayName.trim().isNotEmpty == true
        ? custom!.displayName.trim()
        : skillClientDisplayName(
            cid,
            fallback:
                mcp?.title ?? (targets.isNotEmpty ? targets.first.title : cid),
          );
    out.add(
      _UnifiedAgentEntry(
        clientId: cid,
        displayName: name,
        skillManaged: skillManaged,
        supportsSkill: supportsSkill,
        skillTargets: targets,
        mcpClient: mcp,
        customClient: custom,
        liveMcpConnected: liveClientKinds.contains(cid),
      ),
    );
  }

  out.sort((a, b) {
    if (a.liveMcpConnected != b.liveMcpConnected) {
      return a.liveMcpConnected ? -1 : 1;
    }
    return a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
  });
  return out;
}

/// 无框轻芽工作区脉冲栏：去掉空洞长白条，用紧凑等宽数字、呼吸绿点与按需筛选取代。
class _WorkspacePulseBar extends StatelessWidget {
  const _WorkspacePulseBar({
    required this.online,
    required this.wide,
    required this.desktopEdit,
    required this.busy,
    required this.totalAgents,
    required this.liveAgents,
    required this.mcpConfiguredCount,
    required this.totalSyncedSkills,
    required this.filter,
    required this.onFilterChanged,
    required this.onOpenRules,
    required this.onOpenSnapshots,
    required this.onAddAgent,
  });

  final bool online;
  final bool wide;
  final bool desktopEdit;
  final bool busy;
  final int totalAgents;
  final int liveAgents;
  final int mcpConfiguredCount;
  final int totalSyncedSkills;
  final _AgentQuickFilter filter;
  final ValueChanged<_AgentQuickFilter> onFilterChanged;
  final VoidCallback onOpenRules;
  final VoidCallback onOpenSnapshots;
  final VoidCallback onAddAgent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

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
            style: TextStyle(
              fontSize: 12,
              color: c.textTertiary,
            ),
          ),
        ],
      );
    }

    Widget dotSep() => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Text('·', style: TextStyle(color: c.textTertiary)),
        );

    final summaryRow = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      runSpacing: 6,
      children: [
        if (!online)
          McpStatusDot(color: c.offline, size: 7)
        else if (liveAgents > 0)
          QingyaBreathingDot(color: c.done, size: 7)
        else
          McpStatusDot(
            color: totalAgents > 0 ? c.done : c.textTertiary,
            size: 7,
          ),
        const SizedBox(width: 8),
        if (totalAgents == 0)
          Text(
            '默认不改动任何代理，点击「添加代理」选择要管理的编程助手',
            style: TextStyle(fontSize: 12.5, color: c.textSecondary),
          )
        else ...[
          statSpan('$totalAgents', '个代理'),
          if (liveAgents > 0) ...[
            dotSep(),
            statSpan('$liveAgents', '在线', valueColor: c.done),
          ],
          dotSep(),
          statSpan('$mcpConfiguredCount/$totalAgents', '网关接入'),
          dotSep(),
          statSpan(
            '$totalSyncedSkills',
            '项技能已同步',
            valueColor: totalSyncedSkills > 0 ? c.textPrimary : c.textTertiary,
          ),
        ],
      ],
    );

    final filterControl = totalAgents >= 2
        ? SegmentedToggle<_AgentQuickFilter>(
            compact: true,
            value: filter,
            options: const [
              (_AgentQuickFilter.all, '全部'),
              (_AgentQuickFilter.live, '在线'),
              (_AgentQuickFilter.withSkills, '含技能'),
            ],
            onChanged: onFilterChanged,
          )
        : null;

    final actionButtons = Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (filterControl != null) filterControl,
        McpSoftActionButton(
          label: '路由规则',
          icon: Icons.content_copy_rounded,
          compact: true,
          onTap: onOpenRules,
        ),
        if (!wide && online) ...[
          McpSoftActionButton(
            label: '历史快照',
            icon: Icons.history_rounded,
            compact: true,
            onTap: onOpenSnapshots,
          ),
          if (desktopEdit)
            McpSoftActionButton(
              label: '添加代理',
              icon: Icons.add_rounded,
              primary: true,
              compact: true,
              onTap: busy ? null : onAddAgent,
            ),
        ],
      ],
    );

    if (wide) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
        child: Row(
          children: [
            Expanded(child: summaryRow),
            const SizedBox(width: 12),
            actionButtons,
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          summaryRow,
          const SizedBox(height: 10),
          actionButtons,
        ],
      ),
    );
  }
}

class _UnifiedAgentCardGrid extends StatelessWidget {
  const _UnifiedAgentCardGrid({
    required this.entries,
    required this.desktopEdit,
    required this.machineOnline,
    required this.showAddGhostCard,
    required this.togglingMcpIds,
    required this.togglingSkillIds,
    required this.onAddAgent,
    required this.onOpenDetail,
    required this.onToggleMcp,
    required this.onToggleSkill,
  });

  final List<_UnifiedAgentEntry> entries;
  final bool desktopEdit;
  final bool machineOnline;
  final bool showAddGhostCard;
  final Set<String> togglingMcpIds;
  final Set<String> togglingSkillIds;
  final VoidCallback onAddAgent;
  final ValueChanged<_UnifiedAgentEntry> onOpenDetail;
  final void Function(_UnifiedAgentEntry entry, bool enable) onToggleMcp;
  final void Function(_UnifiedAgentEntry entry, bool enable) onToggleSkill;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        final cols = maxW >= 1880
            ? 5
            : (maxW >= 1360 ? 4 : (maxW >= 960 ? 3 : (maxW >= 600 ? 2 : 1)));
        final colWidth = (maxW - (cols - 1) * 14.0) / cols;
        final sideBySideSlots = colWidth >= 260;
        final totalSlots = entries.length + (showAddGhostCard ? 1 : 0);
        final rowCount = (totalSlots + cols - 1) ~/ cols;

        Widget buildSlot(int index) {
          if (index < entries.length) {
            final entry = entries[index];
            return QingyaEntrance(
              key: ValueKey('agent-card-${entry.clientId}'),
              index: index,
              child: _UnifiedAgentCard(
                entry: entry,
                desktopEdit: desktopEdit,
                machineOnline: machineOnline,
                sideBySideSlots: sideBySideSlots,
                togglingMcp: togglingMcpIds.contains(entry.clientId),
                togglingSkill: togglingSkillIds.contains(entry.clientId),
                onOpenDetail: () => onOpenDetail(entry),
                onToggleMcp: (v) => onToggleMcp(entry, v),
                onToggleSkill: (v) => onToggleSkill(entry, v),
              ),
            );
          }
          if (showAddGhostCard && index == entries.length) {
            return QingyaEntrance(
              key: const ValueKey('agent-card-add-ghost'),
              index: index,
              child: _AddAgentGhostCard(onTap: onAddAgent),
            );
          }
          return const SizedBox.shrink();
        }

        if (cols == 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < totalSlots; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                buildSlot(i),
              ],
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var r = 0; r < rowCount; r++) ...[
              if (r > 0) const SizedBox(height: 14),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var col = 0; col < cols; col++) ...[
                      if (col > 0) const SizedBox(width: 14),
                      Expanded(child: buildSlot(r * cols + col)),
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

/// 轻芽三层精密仪表代理卡片：
/// - 去掉双灰框套娃与高饱和蓝开关墙，拉开「在线主力 / 有技能同步 / 静默待命」视觉层次
/// - 头部展示身份与活度摘要，中部以手账发丝虚线分隔，底部对称双列物理拨档槽直切网关与技能
class _UnifiedAgentCard extends StatelessWidget {
  const _UnifiedAgentCard({
    required this.entry,
    required this.desktopEdit,
    required this.machineOnline,
    required this.sideBySideSlots,
    required this.togglingMcp,
    required this.togglingSkill,
    required this.onOpenDetail,
    required this.onToggleMcp,
    required this.onToggleSkill,
  });

  final _UnifiedAgentEntry entry;
  final bool desktopEdit;
  final bool machineOnline;
  final bool sideBySideSlots;
  final bool togglingMcp;
  final bool togglingSkill;
  final VoidCallback onOpenDetail;
  final ValueChanged<bool> onToggleMcp;
  final ValueChanged<bool> onToggleSkill;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final mcp = entry.mcpClient;
    final mcpOn = mcp?.configured == true;
    final isLive = entry.liveMcpConnected;
    final hasSkills = entry.skillManaged && entry.totalSkillManaged > 0;
    final hasConflicts = entry.totalSkillConflicts > 0;
    final isIdleZero = !isLive && !hasSkills;
    final canToggleMcp =
        desktopEdit && machineOnline && mcp != null && !togglingMcp;
    final canToggleSkill =
        desktopEdit && machineOnline && entry.supportsSkill && !togglingSkill;

    final String mcpStatusLabel;
    if (mcp == null) {
      mcpStatusLabel = '仅技能';
    } else if (isLive) {
      mcpStatusLabel = '已连接';
    } else if (mcpOn) {
      mcpStatusLabel = '已启用';
    } else {
      mcpStatusLabel = '未启用';
    }

    final String skillStatusLabel;
    if (!entry.supportsSkill) {
      skillStatusLabel = '不支持';
    } else if (entry.skillManaged) {
      skillStatusLabel = '${entry.totalSkillManaged} 项';
    } else {
      skillStatusLabel = '未启用';
    }

    // 副行活度摘要（严格不暴露本机目录路径，仅呈现一眼可读的运行与同步活度）
    Widget buildActivitySubtitle() {
      if (isLive) {
        return Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 1.5),
              decoration: BoxDecoration(
                color: c.done.withValues(alpha: c.isDark ? 0.16 : 0.11),
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  QingyaBreathingDot(color: c.done, size: 5.5),
                  const SizedBox(width: 5),
                  Text(
                    '在线连接',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: c.done,
                      height: 1.2,
                    ),
                  ),
                ],
              ),
            ),
            if (hasSkills) ...[
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  '${entry.totalSkillManaged} 项技能',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
            ],
          ],
        );
      }
      if (hasSkills) {
        return Text(
          mcpOn
              ? '网关就绪 · ${entry.totalSkillManaged} 项受管技能'
              : '已同步 ${entry.totalSkillManaged} 项受管技能',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 11.5,
            color: c.textSecondary,
            fontFeatures: kTabularFigures,
          ),
        );
      }
      if (mcpOn || entry.skillManaged) {
        return Text(
          entry.skillManaged ? '已接入 · 暂无受管技能' : '已接入网关',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 11.5,
            color: c.textTertiary,
          ),
        );
      }
      return Text(
        '待配置',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11.5,
          color: c.textTertiary,
        ),
      );
    }

    final cardBorderColor = hasConflicts
        ? c.confirm.withValues(alpha: c.isDark ? 0.45 : 0.36)
        : (isLive
            ? c.done.withValues(alpha: c.isDark ? 0.44 : 0.38)
            : null);

    return DashboardCard(
      padding: EdgeInsets.zero,
      borderColor: cardBorderColor,
      onTap: onOpenDetail,
      child: Stack(
        children: [
          // 在线主力或冲突代理在顶部点亮 2px 轻芽微光细线，一眼拉开视觉层级。
          if (isLive || hasConflicts)
            Positioned(
              left: 16,
              right: 16,
              top: 0,
              child: IgnorePointer(
                child: Container(
                  height: 2,
                  decoration: BoxDecoration(
                    color: hasConflicts ? c.confirm : c.done,
                    borderRadius: const BorderRadius.vertical(
                      bottom: Radius.circular(2),
                    ),
                  ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(15, 14, 15, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                // 1. 身份与活度头部
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Opacity(
                      opacity: isIdleZero && !mcpOn && !entry.skillManaged
                          ? 0.68
                          : 1.0,
                      child: AgentIcon(
                        agent: skillClientAgentSlug(entry.clientId),
                        size: 19,
                        framed: true,
                        frameSize: 36,
                        borderRadius: QingyaRadius.sm,
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  entry.displayName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                    letterSpacing: -0.1,
                                  ),
                                ),
                              ),
                              if (entry.customClient != null) ...[
                                const SizedBox(width: 6),
                                McpTagPill(
                                  label: '自定义',
                                  color: c.textTertiary,
                                  background: c.surfaceSubtle,
                                ),
                              ],
                              if (hasConflicts) ...[
                                const SizedBox(width: 6),
                                McpTagPill(
                                  label: '${entry.totalSkillConflicts} 冲突',
                                  color: c.confirm,
                                  background: c.confirmSoft,
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 3.5),
                          buildActivitySubtitle(),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 17,
                      color: c.textTertiary.withValues(alpha: 0.72),
                    ),
                  ],
                ),
                const SizedBox(height: 13),
                // 2. 手账发丝虚线分隔（呼应活跃日历、星盘与趋势曲线）
                _DashedHorizontalDivider(color: c.divider),
                const SizedBox(height: 10),
                // 3. 底部对称双列轻控槽（去灰框套娃，克制低饱和微开关）
                Builder(
                  builder: (context) {
                    final mcpSlot = _CapabilityToggleSlot(
                      label: '网关',
                      statusText: mcpStatusLabel,
                      emphasized: isLive,
                      mutedZero: false,
                      supported: mcp != null,
                      value: mcpOn,
                      busy: togglingMcp,
                      onChanged: canToggleMcp ? onToggleMcp : null,
                    );
                    final skillSlot = _CapabilityToggleSlot(
                      label: '技能',
                      statusText: skillStatusLabel,
                      emphasized: hasSkills,
                      mutedZero:
                          entry.skillManaged && entry.totalSkillManaged == 0,
                      supported: entry.supportsSkill,
                      value: entry.skillManaged,
                      busy: togglingSkill,
                      onChanged: canToggleSkill ? onToggleSkill : null,
                    );
                    if (!sideBySideSlots) {
                      return Column(
                        children: [
                          mcpSlot,
                          const SizedBox(height: 8),
                          skillSlot,
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(child: mcpSlot),
                        Container(
                          width: 1,
                          height: 24,
                          margin: const EdgeInsets.symmetric(horizontal: 10),
                          color: c.divider,
                        ),
                        Expanded(child: skillSlot),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 轻芽单格能力拨档槽：保留真实 Switch 语义，采用克制低饱和轨道色区分「活跃起效 / 已配置待命 / 关闭」。
class _CapabilityToggleSlot extends StatelessWidget {
  const _CapabilityToggleSlot({
    required this.label,
    required this.statusText,
    required this.emphasized,
    required this.mutedZero,
    required this.supported,
    required this.value,
    required this.busy,
    required this.onChanged,
  });

  final String label;
  final String statusText;

  /// 真正起效态（在线连接 / 已同步 > 0 技能）点亮轻芽嫩芽绿，其余启用态收敛为克制中性墨灰。
  final bool emphasized;
  final bool mutedZero;
  final bool supported;
  final bool value;
  final bool busy;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final statusColor = emphasized
        ? c.done
        : (mutedZero || !value ? c.textTertiary : c.textSecondary);

    final activeTrack = emphasized
        ? c.done.withValues(alpha: c.isDark ? 0.78 : 0.88)
        : Color.lerp(c.textTertiary, c.primary, 0.30)!
            .withValues(alpha: c.isDark ? 0.54 : 0.46);
    final inactiveTrack =
        c.surfaceSubtle.withValues(alpha: c.isDark ? 0.90 : 1.0);

    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w500,
                  color: c.textTertiary,
                  height: 1.2,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                statusText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: emphasized ? FontWeight.w600 : FontWeight.w500,
                  color: statusColor,
                  fontFeatures: kTabularFigures,
                  height: 1.2,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 4),
        if (busy)
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 1.8,
              color: c.textSecondary,
            ),
          )
        else if (!supported)
          Text(
            '—',
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          )
        else
          SizedBox(
            width: 36,
            height: 24,
            child: Transform.scale(
              scale: 0.66,
              alignment: Alignment.centerRight,
              child: Switch(
                value: value,
                onChanged: onChanged,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                thumbColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.selected)) {
                    return Colors.white;
                  }
                  return c.isDark ? c.textSecondary : c.card;
                }),
                trackColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.selected)) {
                    return activeTrack;
                  }
                  return inactiveTrack;
                }),
                trackOutlineColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.selected)) {
                    return Colors.transparent;
                  }
                  return c.border.withValues(alpha: 0.72);
                }),
                trackOutlineWidth: const WidgetStatePropertyAll(1.2),
              ),
            ),
          ),
      ],
    );
  }
}

/// 卡片内手账发丝水平虚线。
class _DashedHorizontalDivider extends StatelessWidget {
  const _DashedHorizontalDivider({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 1,
      child: CustomPaint(painter: _DashedHLinePainter(color: color)),
    );
  }
}

class _DashedHLinePainter extends CustomPainter {
  const _DashedHLinePainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 0.95;
    var x = 0.0;
    final y = size.height * 0.5;
    while (x < size.width) {
      final end = math.min(x + 3.5, size.width);
      canvas.drawLine(Offset(x, y), Offset(end, y), paint);
      x += 7.0;
    }
  }

  @override
  bool shouldRepaint(covariant _DashedHLinePainter oldDelegate) =>
      oldDelegate.color != color;
}

/// 网格末尾发丝虚线「添加更多代理」占位卡：填补多列末行空位并把入口带到视线终点。
class _AddAgentGhostCard extends StatefulWidget {
  const _AddAgentGhostCard({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_AddAgentGhostCard> createState() => _AddAgentGhostCardState();
}

class _AddAgentGhostCardState extends State<_AddAgentGhostCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final stroke = _hovered
        ? c.primary.withValues(alpha: c.isDark ? 0.56 : 0.48)
        : c.border.withValues(alpha: c.isDark ? 0.72 : 0.85);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: QingyaTapScale(
        onTap: widget.onTap,
        pressedScale: 0.985,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: CustomPaint(
            painter: _DashedRRectBorderPainter(
              color: stroke,
              radius: QingyaRadius.md,
            ),
            child: AnimatedContainer(
              duration: QingyaMotion.duration(context, QingyaMotion.fast),
              constraints: const BoxConstraints(minHeight: 112),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: _hovered
                    ? c.card.withValues(alpha: c.isDark ? 0.55 : 0.72)
                    : c.card.withValues(alpha: c.isDark ? 0.22 : 0.35),
                borderRadius: BorderRadius.circular(QingyaRadius.md),
              ),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AnimatedContainer(
                      duration:
                          QingyaMotion.duration(context, QingyaMotion.fast),
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: _hovered ? c.primarySoft : c.surfaceSubtle,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.add_rounded,
                        size: 17,
                        color: _hovered ? c.primary : c.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '添加更多代理',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: _hovered ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '扫描本机已安装的编程助手',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DashedRRectBorderPainter extends CustomPainter {
  const _DashedRRectBorderPainter({
    required this.color,
    required this.radius,
  });

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Offset.zero & size,
          Radius.circular(radius),
        ),
      );
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        final next = math.min(dist + 4.5, metric.length);
        canvas.drawPath(metric.extractPath(dist, next), paint);
        dist += 8.5;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedRRectBorderPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}

/// 右侧代理详情抽屉：集中承载路径复制、分发模式、网关高级配置（含 Diff 预览）、单代理快照与移除代理。
class _AgentDetailDrawer extends ConsumerStatefulWidget {
  const _AgentDetailDrawer({
    required this.machineId,
    required this.machineName,
    required this.machineOnline,
    required this.clientId,
    required this.initialEntry,
    required this.tokens,
    required this.defaultServerKey,
    required this.seedVisibleIds,
  });

  final String machineId;
  final String machineName;
  final bool machineOnline;
  final String clientId;
  final _UnifiedAgentEntry initialEntry;
  final List<MCPEntryToken> tokens;
  final String defaultServerKey;
  final List<String> seedVisibleIds;

  @override
  ConsumerState<_AgentDetailDrawer> createState() => _AgentDetailDrawerState();
}

class _AgentDetailDrawerState extends ConsumerState<_AgentDetailDrawer> {
  bool _togglingMcp = false;
  bool _togglingSkill = false;
  bool _removing = false;
  bool _mcpAdvancedExpanded = false;

  void _closeDrawer() {
    final stack = QingyaDrawerStack.maybeOf(context);
    if (stack != null) {
      stack.closeAll();
    } else {
      Navigator.of(context).pop();
    }
  }

  Future<void> _toggleMcp(_UnifiedAgentEntry entry, bool enable) async {
    final mcp = entry.mcpClient;
    if (mcp == null || _togglingMcp) return;
    setState(() => _togglingMcp = true);
    try {
      final skillSettings = ref.read(skillRepositoryProvider).settings;
      if (!skillSettings.hasWorkspaceAgentsRecord(widget.machineId)) {
        await ref
            .read(skillRepositoryProvider.notifier)
            .addWorkspaceAgents(
              widget.machineId,
              [entry.clientId],
              seedVisibleIds: widget.seedVisibleIds,
            );
      }
      final mcpRepo = ref.read(mcpGatewayRepositoryProvider.notifier);
      if (enable) {
        final key = mcp.serverKey.isNotEmpty
            ? mcp.serverKey
            : (widget.defaultServerKey.isNotEmpty
                ? widget.defaultServerKey
                : kMCPDefaultServerKey);
        await mcpRepo.applyClient(
          machineId: widget.machineId,
          clientId: mcp.client,
          targetPath: mcp.defaultPath,
          serverKey: key,
        );
      } else {
        await mcpRepo.unapplyClient(
          machineId: widget.machineId,
          clientId: mcp.client,
          targetPath: mcp.defaultPath,
          serverKey: mcp.serverKey,
        );
      }
    } finally {
      if (mounted) setState(() => _togglingMcp = false);
    }
  }

  Future<void> _toggleSkill(_UnifiedAgentEntry entry, bool enable) async {
    if (!entry.supportsSkill || _togglingSkill) return;
    setState(() => _togglingSkill = true);
    try {
      final skillRepo = ref.read(skillRepositoryProvider.notifier);
      if (enable) {
        await skillRepo.addManagedClients(
          widget.machineId,
          [entry.clientId],
          seedVisibleIds: widget.seedVisibleIds,
        );
      } else {
        await skillRepo.removeManagedClient(
          widget.machineId,
          entry.clientId,
          seedVisibleIds: widget.seedVisibleIds,
        );
      }
    } finally {
      if (mounted) setState(() => _togglingSkill = false);
    }
  }

  Future<void> _confirmRemoveAgent(_UnifiedAgentEntry entry) async {
    final ok = await showMcpConfirmDialog(
      context,
      title: '从工作区移除 ${entry.displayName}',
      message:
          '移除后将一并关闭该代理的网关接入与技能同步（自动生成备份快照，不影响代理自身原有配置），并从当前工作区列表中移除。',
      confirmLabel: '确认移除',
      danger: true,
    );
    if (!ok || !mounted) return;
    setState(() => _removing = true);
    try {
      final mcp = entry.mcpClient;
      if (mcp != null && mcp.configured && widget.machineOnline) {
        await ref.read(mcpGatewayRepositoryProvider.notifier).unapplyClient(
              machineId: widget.machineId,
              clientId: mcp.client,
              targetPath: mcp.defaultPath,
              serverKey: mcp.serverKey,
            );
      }
      final removed = await ref
          .read(skillRepositoryProvider.notifier)
          .removeWorkspaceAgent(
            widget.machineId,
            entry.clientId,
            seedVisibleIds: widget.seedVisibleIds,
            deleteCustomDefinition: entry.customClient != null,
          );
      if (!mounted) return;
      if (removed) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('已从工作区移除 ${entry.displayName}')),
          );
        _closeDrawer();
      }
    } finally {
      if (mounted) setState(() => _removing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final drawerStack = QingyaDrawerStack.maybeOf(context);
    final showTopHeader = drawerStack == null || drawerStack.depth <= 1;
    final desktopEdit = isMcpDesktopEditMode(context);
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);
    final skillState = ref.watch(skillRepositoryProvider);
    final mcpDetail = mcpState.detailFor(widget.machineId);
    final mcpScan = mcpState.scanResults[widget.machineId];
    final mcpClients = _mergeMcpClientStatuses(
      detailStatuses: mcpDetail?.clientStatuses ?? const [],
      scanStatuses: mcpScan?.clients ?? const [],
    );
    final liveClientKinds = <String>{
      for (final s in mcpDetail?.activeSessions ?? const <MCPActiveSession>[])
        if (s.clientKind.trim().isNotEmpty)
          normalizeWorkspaceClientId(s.clientKind),
    };
    final skillMachine = skillState.statusFor(widget.machineId);
    final liveList = _buildUnifiedAgents(
      machineId: widget.machineId,
      mcpClients: mcpClients,
      liveClientKinds: liveClientKinds,
      skillState: skillState,
      skillMachine: skillMachine,
    );
    final entry = liveList
            .where((e) => e.clientId == widget.clientId)
            .firstOrNull ??
        widget.initialEntry;
    final mcp = entry.mcpClient;
    final overrideMode =
        skillState.settings.agentDeployModes[entry.clientId] ??
            (entry.customClient?.deployMode ?? kSkillDeployModeAuto);

    final pathItems = <(String, String)>[];
    if (mcp != null && mcp.defaultPath.trim().isNotEmpty) {
      pathItems.add(('网关配置文件', mcp.defaultPath.trim()));
    }
    final seenDirs = <String>{};
    for (final t in entry.skillTargets) {
      final dir = t.skillsDir.trim();
      if (dir.isEmpty || !seenDirs.add(dir)) continue;
      final label = t.environment == kSkillClientEnvNative
          ? '全局技能目录'
          : '技能目录 · ${skillClientEnvLabel(t.environment)}';
      pathItems.add((label, dir));
    }
    if (entry.customClient != null &&
        entry.customClient!.projectPath.trim().isNotEmpty) {
      pathItems.add(('项目级相对目录', entry.customClient!.projectPath.trim()));
    }

    final reloadHints = <String>{
      for (final t in entry.skillTargets)
        if (t.reloadHint.trim().isNotEmpty) t.reloadHint.trim(),
    };

    return Material(
      color: Colors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showTopHeader) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      entry.displayName,
                      style: TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: _closeDrawer,
                    icon: Icon(
                      Icons.close_rounded,
                      size: 19,
                      color: c.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: c.divider),
          ],
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 1. 代理头部摘要
                  Row(
                    children: [
                      AgentIcon(
                        agent: skillClientAgentSlug(entry.clientId),
                        size: 22,
                        framed: true,
                        frameSize: 42,
                        borderRadius: QingyaRadius.md,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    entry.displayName,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                ),
                                if (entry.liveMcpConnected) ...[
                                  const SizedBox(width: 8),
                                  McpTagPill(
                                    label: '网关在线',
                                    color: c.done,
                                    background: c.doneSoft,
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '标识 ${entry.clientId} · 设备 ${widget.machineName}',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (desktopEdit && entry.customClient != null)
                        McpSoftActionButton(
                          label: '编辑自定义代理',
                          icon: Icons.edit_outlined,
                          compact: true,
                          onTap: () => unawaited(
                            showCustomSkillClientDialog(
                              context,
                              existing: entry.customClient,
                              machineId: widget.machineId,
                              seedVisibleIds: widget.seedVisibleIds,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 18),

                  // 2. 独立能力开关
                  _DrawerSectionTitle(title: '接管能力'),
                  const SizedBox(height: 8),
                  if (mcp != null) ...[
                    QingyaSwitchRow(
                      title: 'MCP 网关接入',
                      subtitle: mcp.configured
                          ? '已写入网关配置（服务键名 ${mcp.serverKey.isNotEmpty ? mcp.serverKey : widget.defaultServerKey}）'
                          : '开启后自动向该代理写入网关地址并备份原配置',
                      value: mcp.configured,
                      onChanged: (desktopEdit &&
                              widget.machineOnline &&
                              !_togglingMcp)
                          ? (v) => unawaited(_toggleMcp(entry, v))
                          : null,
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (entry.supportsSkill)
                    QingyaSwitchRow(
                      title: '技能目录同步',
                      subtitle: entry.skillManaged
                          ? '已同步 ${entry.totalSkillManaged} 项技能${entry.totalSkillUnmanaged > 0 ? ' · 本地未纳管 ${entry.totalSkillUnmanaged}' : ''}${entry.totalSkillConflicts > 0 ? ' · ${entry.totalSkillConflicts} 项冲突待处理' : ''}'
                          : '开启后自动按技能库分配关系向该代理投放技能',
                      value: entry.skillManaged,
                      onChanged: (desktopEdit &&
                              widget.machineOnline &&
                              !_togglingSkill)
                          ? (v) => unawaited(_toggleSkill(entry, v))
                          : null,
                    ),

                  // 3. 路径与生效说明
                  if (pathItems.isNotEmpty) ...[
                    const SizedBox(height: 20),
                    _DrawerSectionTitle(title: '目录与配置路径'),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle.withValues(
                          alpha: c.isDark ? 0.45 : 0.65,
                        ),
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        border: Border.all(
                          color: c.hairline.withValues(alpha: 0.7),
                          width: 0.8,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < pathItems.length; i++) ...[
                            if (i > 0) Divider(height: 1, color: c.divider),
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          pathItems[i].$1,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        SelectableText(
                                          pathItems[i].$2,
                                          style: qingyaMonoStyle(
                                            size: 12,
                                            color: c.textPrimary,
                                            tabular: false,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  QingyaInlineGhostPill(
                                    label: '复制',
                                    icon: Icons.copy_rounded,
                                    onTap: () => copyMcpText(
                                      context,
                                      pathItems[i].$1,
                                      pathItems[i].$2,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          if (reloadHints.isNotEmpty) ...[
                            Divider(height: 1, color: c.divider),
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Text(
                                '生效说明：${reloadHints.join('；')}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],

                  // 4. 技能分发策略
                  if (entry.supportsSkill && desktopEdit) ...[
                    const SizedBox(height: 20),
                    _DrawerSectionTitle(title: '技能分发方式'),
                    const SizedBox(height: 8),
                    if (entry.allCrossBoundary)
                      Text(
                        '跨系统环境目录自动使用受管副本方式同步，确保目标环境可正常读取。',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      )
                    else
                      QingyaOptionPills<String>(
                        value: overrideMode,
                        options: const [
                          (kSkillDeployModeAuto, '自适应（优先软链）'),
                          (kSkillDeployModeSymlink, '软链接'),
                          (kSkillDeployModeCopy, '受管副本'),
                        ],
                        onChanged: (next) => unawaited(
                          ref
                              .read(skillRepositoryProvider.notifier)
                              .setAgentDeployMode(entry.clientId, next),
                        ),
                      ),
                  ],

                  // 5. 网关高级接入配置
                  if (mcp != null && desktopEdit && widget.machineOnline) ...[
                    const SizedBox(height: 20),
                    QingyaFormAdvancedSection(
                      title: '网关高级配置与差异预览',
                      summary: mcp.serverKey.isNotEmpty
                          ? '键名 ${mcp.serverKey}'
                          : '自定义键名 · 令牌绑定 · 配置差异',
                      expanded: _mcpAdvancedExpanded,
                      onToggle: () => setState(
                        () => _mcpAdvancedExpanded = !_mcpAdvancedExpanded,
                      ),
                      child: McpClientAdvancedConfigPanel(
                        machineId: widget.machineId,
                        clientStatus: mcp,
                        tokens: widget.tokens,
                        defaultServerKey: widget.defaultServerKey,
                        autoLoadPreview: false,
                        showSubmitButton: true,
                      ),
                    ),
                  ],

                  // 6. 快照与移除代理
                  const SizedBox(height: 24),
                  Divider(height: 1, color: c.divider),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      McpSoftActionButton(
                        label: '查看该代理历史快照',
                        icon: Icons.history_rounded,
                        compact: true,
                        onTap: () => unawaited(
                          showWorkspaceSnapshotsSheet(
                            context,
                            machineId: widget.machineId,
                            machineName: widget.machineName,
                            filterClientId: entry.clientId,
                            filterClientName: entry.displayName,
                            initialTab: mcp != null ? 0 : 1,
                          ),
                        ),
                      ),
                      if (desktopEdit)
                        McpSoftActionButton(
                          label: '移除代理',
                          icon: Icons.delete_outline_rounded,
                          danger: true,
                          compact: true,
                          loading: _removing,
                          onTap: _removing
                              ? null
                              : () => unawaited(_confirmRemoveAgent(entry)),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DrawerSectionTitle extends StatelessWidget {
  const _DrawerSectionTitle({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        color: context.qingya.textSecondary,
      ),
    );
  }
}

/// 统一历史快照弹窗：顶部支持「网关配置 | 技能目录」切换与单代理过滤。
class _WorkspaceSnapshotsSheet extends StatefulWidget {
  const _WorkspaceSnapshotsSheet({
    required this.machineId,
    required this.machineName,
    this.filterClientId,
    this.filterClientName,
    this.initialTab = 0,
  });

  final String machineId;
  final String machineName;
  final String? filterClientId;
  final String? filterClientName;
  final int initialTab;

  @override
  State<_WorkspaceSnapshotsSheet> createState() =>
      _WorkspaceSnapshotsSheetState();
}

class _WorkspaceSnapshotsSheetState extends State<_WorkspaceSnapshotsSheet> {
  late int _tab = widget.initialTab.clamp(0, 1);
  bool _reverseTab = false;
  late String? _filterClientId = widget.filterClientId;
  final _mcpKey = GlobalKey<McpSnapshotsListViewState>();
  final _skillKey = GlobalKey<SkillSnapshotsListViewState>();

  void _refreshActive() {
    if (_tab == 0) {
      _mcpKey.currentState?.reload();
    } else {
      _skillKey.currentState?.reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final hasFilter =
        _filterClientId != null && _filterClientId!.trim().isNotEmpty;
    final filterLabel =
        (widget.filterClientName ?? '').trim().isNotEmpty
            ? widget.filterClientName!.trim()
            : (_filterClientId ?? '');

    return QingyaModalScaffold(
      title: '历史快照 · ${widget.machineName}',
      subtitle: '自动保留修改与移除前的备份，可随时对比或恢复',
      scrollable: false,
      showFooter: false,
      bodyPadding: EdgeInsets.zero,
      headerTrailing: IconButton(
        tooltip: '刷新快照',
        visualDensity: VisualDensity.compact,
        onPressed: _refreshActive,
        icon: Icon(Icons.refresh_rounded, size: 18, color: c.textSecondary),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
            child: Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SegmentedToggle<int>(
                  compact: true,
                  value: _tab,
                  options: const [
                    (0, '网关配置'),
                    (1, '技能目录'),
                  ],
                  onChanged: (v) => setState(() {
                    _reverseTab = v < _tab;
                    _tab = v;
                  }),
                ),
                if (hasFilter)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '仅看 $filterLabel',
                        style: TextStyle(fontSize: 12, color: c.textSecondary),
                      ),
                      const SizedBox(width: 6),
                      QingyaInlineGhostPill(
                        label: '全部代理',
                        onTap: () => setState(() => _filterClientId = null),
                      ),
                    ],
                  ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Expanded(
            child: QingyaSharedAxisSwitcher(
              reverse: _reverseTab,
              fillAvailableSpace: true,
              child: _tab == 0
                  ? McpSnapshotsListView(
                      key: _mcpKey,
                      machineId: widget.machineId,
                      filterClientId: _filterClientId,
                    )
                  : SkillSnapshotsListView(
                      key: _skillKey,
                      machineId: widget.machineId,
                      filterClientId: _filterClientId,
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PendingAgentChoice {
  const _PendingAgentChoice({
    required this.enableMcp,
    required this.enableSkill,
  });

  final bool enableMcp;
  final bool enableSkill;

  _PendingAgentChoice copyWith({bool? enableMcp, bool? enableSkill}) {
    return _PendingAgentChoice(
      enableMcp: enableMcp ?? this.enableMcp,
      enableSkill: enableSkill ?? this.enableSkill,
    );
  }
}

/// 一步式「添加编码代理」弹窗：勾选代理行时内联展示 `[网关]` 与 `[技能]` 迷你开关，无弹中弹。
class _AddWorkspaceAgentSheet extends ConsumerStatefulWidget {
  const _AddWorkspaceAgentSheet({
    required this.machineId,
    required this.machineName,
    required this.machineOnline,
    required this.tokens,
    required this.defaultServerKey,
    required this.currentVisibleIds,
  });

  final String machineId;
  final String machineName;
  final bool machineOnline;
  final List<MCPEntryToken> tokens;
  final String defaultServerKey;
  final List<String> currentVisibleIds;

  @override
  ConsumerState<_AddWorkspaceAgentSheet> createState() =>
      _AddWorkspaceAgentSheetState();
}

class _AddWorkspaceAgentSheetState
    extends ConsumerState<_AddWorkspaceAgentSheet> {
  bool _scanning = true;
  bool _saving = false;
  bool _otherExpanded = false;
  String? _error;
  SkillScanResult? _skillProbe;
  MCPClientScanResult? _mcpScan;
  final Map<String, _PendingAgentChoice> _selections = {};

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
    final skillRepo = ref.read(skillRepositoryProvider.notifier);
    final mcpRepo = ref.read(mcpGatewayRepositoryProvider.notifier);
    final results = await Future.wait<dynamic>([
      skillRepo.probeInstalledAgents(widget.machineId),
      mcpRepo.scanClients(widget.machineId),
    ]);
    if (!mounted) return;
    final sRes = results[0] as SkillScanResult?;
    final mRes = results[1] as MCPClientScanResult?;
    setState(() {
      _skillProbe = sRes;
      _mcpScan = mRes;
      _scanning = false;
      if (sRes == null && mRes == null) {
        _error = ref.read(skillRepositoryProvider).error ??
            ref.read(mcpGatewayRepositoryProvider).error ??
            '未能扫描到本机已安装的编码代理';
      }
    });
  }

  void _toggleRowSelection({
    required String clientId,
    required MCPClientSetupStatus? mcp,
    required bool supportsSkill,
  }) {
    setState(() {
      if (_selections.containsKey(clientId)) {
        _selections.remove(clientId);
      } else {
        _selections[clientId] = _PendingAgentChoice(
          enableMcp: mcp != null && widget.machineOnline,
          enableSkill: supportsSkill,
        );
      }
    });
  }

  Future<void> _confirmAdd(Map<String, MCPClientSetupStatus> mcpById) async {
    if (_selections.isEmpty) return;
    setState(() {
      _saving = true;
      _error = null;
    });

    final allSelectedIds = _selections.keys.toList();
    final skillIds = [
      for (final e in _selections.entries)
        if (e.value.enableSkill) e.key,
    ];
    final mcpIds = [
      for (final e in _selections.entries)
        if (e.value.enableMcp && mcpById[e.key] != null) e.key,
    ];

    final ok = await ref
        .read(skillRepositoryProvider.notifier)
        .addWorkspaceAgents(
          widget.machineId,
          allSelectedIds,
          enableSkillClientIds: skillIds,
          seedVisibleIds: widget.currentVisibleIds,
        );
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _saving = false;
        _error = ref.read(skillRepositoryProvider).error ?? '添加代理失败';
      });
      return;
    }

    final mcpErrors = <String>[];
    final mcpRepo = ref.read(mcpGatewayRepositoryProvider.notifier);
    for (final cid in mcpIds) {
      final st = mcpById[cid];
      if (st == null || st.configured) continue;
      try {
        await mcpRepo.applyClient(
          machineId: widget.machineId,
          clientId: st.client,
          targetPath: st.defaultPath,
          serverKey: widget.defaultServerKey,
        );
      } catch (e) {
        mcpErrors.add('${st.title}: $e');
      }
    }

    if (!mounted) return;
    setState(() => _saving = false);
    if (mcpErrors.isNotEmpty) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              '代理已添加，部分网关写入未完成：${mcpErrors.first}',
            ),
          ),
        );
    } else {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('已添加 ${allSelectedIds.length} 个编码代理到工作区')),
        );
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final skillSettings = ref.watch(
      skillRepositoryProvider.select((s) => s.settings),
    );
    final mcpState = ref.watch(mcpGatewayRepositoryProvider);

    final alreadyInWorkspace = skillSettings.hasWorkspaceAgentsRecord(
      widget.machineId,
    )
        ? skillSettings
            .workspaceAgentsFor(widget.machineId)
            .map(normalizeWorkspaceClientId)
            .toSet()
        : widget.currentVisibleIds.map(normalizeWorkspaceClientId).toSet();

    final mcpClients = _mergeMcpClientStatuses(
      detailStatuses:
          mcpState.detailFor(widget.machineId)?.clientStatuses ?? const [],
      scanStatuses: _mcpScan?.clients ??
          mcpState.scanResults[widget.machineId]?.clients ??
          const [],
    );
    final mcpById = <String, MCPClientSetupStatus>{
      for (final cl in mcpClients)
        if (normalizeWorkspaceClientId(cl.client).isNotEmpty)
          normalizeWorkspaceClientId(cl.client): cl,
    };

    final skillDetectedIds = <String>{};
    final skillSupportedIds = <String>{};
    final skillCountById = <String, int>{};
    for (final cl in _skillProbe?.clients ?? const <SkillClientStatus>[]) {
      if (cl.environment == kSkillClientEnvProject) continue;
      final cid = normalizeWorkspaceClientId(cl.clientId);
      if (cid.isEmpty || cid == 'universal') continue;
      skillSupportedIds.add(cid);
      if (cl.installed) {
        skillDetectedIds.add(cid);
        skillCountById[cid] =
            (skillCountById[cid] ?? 0) + cl.managedCount + cl.unmanagedCount;
      }
    }

    final detectedIds = <String>{
      ...skillDetectedIds,
      for (final e in mcpById.entries)
        if (e.value.installed || e.value.configured) e.key,
    }.toList()
      ..sort((a, b) {
        final aAdded = alreadyInWorkspace.contains(a) ? 1 : 0;
        final bAdded = alreadyInWorkspace.contains(b) ? 1 : 0;
        if (aAdded != bAdded) return aAdded.compareTo(bAdded);
        return skillClientDisplayName(a)
            .toLowerCase()
            .compareTo(skillClientDisplayName(b).toLowerCase());
      });

    final undetectedIds = <String>{
      for (final e in mcpById.entries)
        if (!detectedIds.contains(e.key) && !alreadyInWorkspace.contains(e.key))
          e.key,
      for (final cid in skillSupportedIds)
        if (!detectedIds.contains(cid) && !alreadyInWorkspace.contains(cid))
          cid,
    }.toList()
      ..sort(
        (a, b) => skillClientDisplayName(a)
            .toLowerCase()
            .compareTo(skillClientDisplayName(b).toLowerCase()),
      );

    return QingyaModalScaffold(
      title: '添加编码代理 · ${widget.machineName}',
      subtitle: '勾选要纳入工作区的代理，并按需开启网关接入或技能同步',
      scrollable: false,
      bodyPadding: EdgeInsets.zero,
      errorText: _error,
      headerTrailing: IconButton(
        tooltip: '重新扫描',
        visualDensity: VisualDensity.compact,
        onPressed: _scanning ? null : () => unawaited(_runScan()),
        icon: Icon(Icons.refresh_rounded, size: 18, color: c.textSecondary),
      ),
      footerLeading: Align(
        alignment: Alignment.centerLeft,
        child: McpSoftActionButton(
          label: '自定义代理',
          icon: Icons.create_new_folder_outlined,
          compact: true,
          onTap: _saving
              ? null
              : () async {
                  final added = await showCustomSkillClientDialog(
                    context,
                    machineId: widget.machineId,
                    seedVisibleIds: widget.currentVisibleIds,
                  );
                  if (added == true && context.mounted) {
                    Navigator.of(context).pop(true);
                  }
                },
        ),
      ),
      confirmLabel: _selections.isEmpty
          ? '添加代理'
          : '添加代理 (${_selections.length})',
      confirmIcon: Icons.check_rounded,
      confirmLoading: _saving,
      onConfirm: (_saving || _selections.isEmpty)
          ? null
          : () => unawaited(_confirmAdd(mcpById)),
      child: _scanning
          ? const Center(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 48),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(strokeWidth: 2),
                    SizedBox(height: 12),
                    Text('正在扫描本机已安装的编码代理…'),
                  ],
                ),
              ),
            )
          : SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(22, 14, 22, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (detectedIds.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 28),
                      child: Center(
                        child: Text(
                          '未检测到默认安装路径下的编码代理，可在下方展开全部代理或点击左下角添加自定义代理。',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 13, color: c.textTertiary),
                        ),
                      ),
                    )
                  else
                    for (var i = 0; i < detectedIds.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _buildAgentSelectRow(
                        c,
                        clientId: detectedIds[i],
                        mcp: mcpById[detectedIds[i]],
                        supportsSkill:
                            skillSupportedIds.contains(detectedIds[i]) ||
                                skillClientDisplayName(detectedIds[i]) !=
                                    detectedIds[i],
                        skillCount: skillCountById[detectedIds[i]] ?? 0,
                        alreadyAdded:
                            alreadyInWorkspace.contains(detectedIds[i]),
                      ),
                    ],
                  if (undetectedIds.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    QingyaFormAdvancedSection(
                      title: '其他未检测到默认路径的代理（${undetectedIds.length}）',
                      summary: '可手动添加至工作区',
                      expanded: _otherExpanded,
                      onToggle: () =>
                          setState(() => _otherExpanded = !_otherExpanded),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < undetectedIds.length; i++) ...[
                            if (i > 0) const SizedBox(height: 8),
                            _buildAgentSelectRow(
                              c,
                              clientId: undetectedIds[i],
                              mcp: mcpById[undetectedIds[i]],
                              supportsSkill:
                                  skillSupportedIds
                                          .contains(undetectedIds[i]) ||
                                      skillClientDisplayName(
                                            undetectedIds[i],
                                          ) !=
                                          undetectedIds[i],
                              skillCount: 0,
                              alreadyAdded: false,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
    );
  }

  Widget _buildAgentSelectRow(
    QingyaPalette c, {
    required String clientId,
    required MCPClientSetupStatus? mcp,
    required bool supportsSkill,
    required int skillCount,
    required bool alreadyAdded,
  }) {
    final choice = _selections[clientId];
    final selected = choice != null;
    final name = skillClientDisplayName(
      clientId,
      fallback: mcp?.title ?? clientId,
    );

    final capParts = <String>[
      if (mcp != null) '支持网关',
      if (supportsSkill)
        skillCount > 0 ? '已有 $skillCount 项本地技能' : '支持技能同步',
    ];

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      onTap: alreadyAdded
          ? null
          : () => _toggleRowSelection(
                clientId: clientId,
                mcp: mcp,
                supportsSkill: supportsSkill,
              ),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: selected
              ? (c.isDark
                  ? c.card.withValues(alpha: 0.9)
                  : c.surfaceSubtle.withValues(alpha: 0.95))
              : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.38 : 0.55),
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          border: Border.all(
            color: selected
                ? c.textPrimary.withValues(alpha: c.isDark ? 0.45 : 0.55)
                : c.hairline.withValues(alpha: 0.7),
            width: selected ? 1.0 : 0.8,
          ),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 22,
              height: 22,
              child: Checkbox(
                value: alreadyAdded || selected,
                onChanged: alreadyAdded
                    ? null
                    : (_) => _toggleRowSelection(
                          clientId: clientId,
                          mcp: mcp,
                          supportsSkill: supportsSkill,
                        ),
              ),
            ),
            const SizedBox(width: 10),
            AgentIcon(
              agent: skillClientAgentSlug(clientId),
              size: 17,
              framed: true,
              frameSize: 32,
              borderRadius: QingyaRadius.sm,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: alreadyAdded ? c.textSecondary : c.textPrimary,
                    ),
                  ),
                  if (capParts.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      capParts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (alreadyAdded)
              McpTagPill(
                label: '已在工作区',
                color: c.textTertiary,
                background: c.surfaceSubtle,
              )
            else if (selected)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (mcp != null)
                    _MiniCapabilityToggle(
                      label: '网关',
                      active: choice.enableMcp,
                      onTap: !widget.machineOnline
                          ? null
                          : () => setState(() {
                                _selections[clientId] = choice.copyWith(
                                  enableMcp: !choice.enableMcp,
                                );
                              }),
                    ),
                  if (mcp != null && supportsSkill) const SizedBox(width: 6),
                  if (supportsSkill)
                    _MiniCapabilityToggle(
                      label: '技能',
                      active: choice.enableSkill,
                      onTap: () => setState(() {
                        _selections[clientId] = choice.copyWith(
                          enableSkill: !choice.enableSkill,
                        );
                      }),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _MiniCapabilityToggle extends StatelessWidget {
  const _MiniCapabilityToggle({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4.5),
        decoration: BoxDecoration(
          color: active ? c.textPrimary : c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
          border: Border.all(
            color: active ? c.textPrimary : c.hairline,
            width: 0.85,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              active ? Icons.check_rounded : Icons.remove_rounded,
              size: 12,
              color: active ? c.card : c.textTertiary,
            ),
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: active ? c.card : c.textSecondary,
                height: 1.1,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
