import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../empty_state.dart';
import '../status_dot.dart';
import 'mcp_common_widgets.dart';
import 'mcp_editors.dart';

/// Tab 1：总览与设备（多设备网关舰队状态、前缀缓存同步、全局策略与活跃会话）。
class McpOverviewTab extends ConsumerWidget {
  const McpOverviewTab({
    super.key,
    required this.state,
    required this.selectedMachineId,
    required this.onSelectMachine,
    required this.onJumpToDeviceTab,
  });

  final McpGatewayState state;
  final String? selectedMachineId;
  final ValueChanged<String> onSelectMachine;
  final ValueChanged<String> onJumpToDeviceTab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final desktopEdit = isMcpDesktopEditMode(context);
    final machines = state.machines;
    final config = state.config;
    final settings = state.settings;
    final repo = ref.read(mcpGatewayRepositoryProvider.notifier);

    final runningGateways =
        machines.where((m) => m.online && m.summary.isRunning).length;
    final totalActiveSessions = machines.fold<int>(
      0,
      (sum, m) => sum + m.summary.activeSessions,
    );
    final totalExposedTools = machines.fold<int>(
      0,
      (maxTools, m) =>
          m.summary.exposedTools > maxTools ? m.summary.exposedTools : maxTools,
    );
    final maxTokens = machines.fold<int>(
      0,
      (maxTok, m) =>
          m.summary.estimatedTokens > maxTok ? m.summary.estimatedTokens : maxTok,
    );
    final totalMemory = machines.fold<int>(
      0,
      (sum, m) => sum + m.summary.totalMemoryBytes,
    );

    final selectedDetail =
        selectedMachineId != null ? state.detailFor(selectedMachineId!) : null;
    final pendingMachines = machines
        .where((m) => m.online && m.summary.pendingSyncSessions > 0)
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MetricStrip(
          items: [
            MetricStripItem(
              label: '运行中网关',
              value: '$runningGateways / ${machines.length}',
              accent: runningGateways > 0 ? c.done : c.textTertiary,
              subtext: '配置版本 v${config?.version ?? state.overview?.configVersion ?? 1}',
            ),
            MetricStripItem(
              label: '活跃 MCP 会话',
              value: '$totalActiveSessions',
              accent: totalActiveSessions > 0 ? c.primary : c.textTertiary,
              subtext: pendingMachines.isNotEmpty
                  ? '${pendingMachines.fold<int>(0, (s, m) => s + m.summary.pendingSyncSessions)} 个待同步变更'
                  : '前缀缓存一致',
            ),
            MetricStripItem(
              label: '工具与词元估算',
              value: '$totalExposedTools 工具',
              accent: c.agentOpencode,
              subtext: maxTokens > 0
                  ? '单机约 ~${formatTokens(maxTokens)} tok'
                  : '连接上游后自动估算',
            ),
            MetricStripItem(
              label: '托管进程内存',
              value: formatMemoryBytes(totalMemory),
              accent: c.agentCodex,
              subtext: '支持按需唤醒与一键休眠',
            ),
          ],
        ),
        for (final pm in pendingMachines) ...[
          const SizedBox(height: 12),
          McpPendingSyncBanner(
            pendingSessions: pm.summary.pendingSyncSessions,
            machineLabel: pm.machineName,
            busy: state.busyHint != null,
            onFlush: () => unawaited(
              repo.flushPrefixCache(pm.machineId).then((res) {
                if (context.mounted && res != null && res.ok) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        '已向 ${pm.machineName} 的 ${res.syncedSessions} 个活跃会话推送工具更新',
                      ),
                    ),
                  );
                }
              }),
            ),
          ),
        ],
        const SizedBox(height: 14),
        DashboardCard(
          title: '全局网关策略',
          subtitle:
              '默认键名 ${settings.defaultServerKey} · 端口 ${settings.defaultListenPort} · 工具名预算 ${settings.toolNameBudget} 字符 · 升级排空 ${settings.drainTimeoutSec}s',
          trailing: desktopEdit
              ? FilledButton.tonalIcon(
                  onPressed: () async {
                    final next = await showMcpSettingsEditorSheet(
                      context,
                      initial: settings,
                    );
                    if (next != null) {
                      await repo.updateSettings(next);
                    }
                  },
                  icon: const Icon(Icons.tune_rounded, size: 15),
                  label: const Text('编辑策略', style: TextStyle(fontSize: 12)),
                )
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  McpTagPill(
                    label: settings.defaultEnabled ? '新设备默认启用' : '新设备默认关闭',
                    color: settings.defaultEnabled ? c.done : c.textSecondary,
                    background:
                        settings.defaultEnabled ? c.doneSoft : c.surfaceSubtle,
                  ),
                  McpTagPill(
                    label: settings.freezeSessionTools
                        ? '前缀缓存冻结：开启'
                        : '前缀缓存冻结：关闭',
                    color: settings.freezeSessionTools ? c.primary : c.working,
                    background: settings.freezeSessionTools
                        ? c.primarySoft
                        : c.workingSoft,
                  ),
                  McpTagPill(
                    label: settings.recordCallPayloads
                        ? '本机脱敏明细：留存'
                        : '本机脱敏明细：关闭',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                  ),
                  McpTagPill(
                    label: '保留 ${settings.callLogRetentionDays} 天调用摘要',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                  ),
                ],
              ),
              if (!desktopEdit) ...[
                const SizedBox(height: 10),
                const McpDesktopOnlyHintCard(
                  compact: true,
                  subtitle: '全局运行策略参数请在轻芽桌面端修改；手机端可直接控制下方设备网关开关与休眠。',
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),
        DashboardCard(
          title: '多设备网关舰队',
          subtitle: '每台设备仅监听本机回环地址，自动同步中心配置并支持断网离线缓存',
          child: machines.isEmpty
              ? const EmptyState(
                  compact: true,
                  icon: Icons.hub_outlined,
                  title: '暂无已接入设备',
                  subtitle: '在设备页配对电脑后，监测端将自动上报本地 MCP 网关状态',
                )
              : Column(
                  children: [
                    for (var i = 0; i < machines.length; i++) ...[
                      if (i > 0) Divider(height: 20, color: c.divider),
                      _MachineGatewayRow(
                        item: machines[i],
                        latestConfigVersion: config?.version ?? 1,
                        selected: machines[i].machineId == selectedMachineId,
                        busy: state.busyHint != null,
                        onSelect: () => onSelectMachine(machines[i].machineId),
                        onToggleEnabled: (enabled) => unawaited(
                          repo.toggleMachineGateway(
                            machines[i].machineId,
                            enabled,
                          ),
                        ),
                        onSync: () => unawaited(
                          repo.syncMachineConfig(machines[i].machineId).then((_) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    '已触发 ${machines[i].machineName} 立即拉取配置',
                                  ),
                                ),
                              );
                            }
                          }),
                        ),
                        onSleepAll: () => unawaited(
                          repo
                              .sleepAllServices(machines[i].machineId)
                              .then((res) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    '${machines[i].machineName} 已休眠 ${res?.sleptCount ?? 0} 个托管服务',
                                  ),
                                ),
                              );
                            }
                          }),
                        ),
                        onManageDevice: () =>
                            onJumpToDeviceTab(machines[i].machineId),
                      ),
                    ],
                  ],
                ),
        ),
        if (selectedDetail != null) ...[
          const SizedBox(height: 14),
          DashboardCard(
            title: '活跃客户端会话 · ${selectedDetail.machineName}',
            subtitle: selectedDetail.activeSessions.isEmpty
                ? '当前没有已连接的本地 MCP 客户端会话'
                : '共 ${selectedDetail.activeSessions.length} 个会话，支持查看路由模式与前缀缓存冻结状态',
            trailing: selectedDetail.summary.pendingSyncSessions > 0
                ? TextButton.icon(
                    onPressed: () => unawaited(
                      repo.flushPrefixCache(selectedDetail.machineId),
                    ),
                    icon: const Icon(Icons.sync_rounded, size: 15),
                    label: const Text('全部推送', style: TextStyle(fontSize: 12)),
                  )
                : null,
            child: selectedDetail.activeSessions.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      '当 Claude Code、Codex、Cursor 等客户端接入本地网关后，会话将实时显示在这里。',
                      style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                    ),
                  )
                : Column(
                    children: [
                      for (var i = 0;
                          i < selectedDetail.activeSessions.length;
                          i++) ...[
                        if (i > 0) Divider(height: 16, color: c.divider),
                        _ActiveSessionRow(
                          session: selectedDetail.activeSessions[i],
                          onFlushOne: selectedDetail.activeSessions[i].pendingSync
                              ? () => unawaited(
                                    repo.flushPrefixCache(
                                      selectedDetail.machineId,
                                      sessionIds: [
                                        selectedDetail
                                            .activeSessions[i].sessionId,
                                      ],
                                    ),
                                  )
                              : null,
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ],
    );
  }
}

class _MachineGatewayRow extends StatelessWidget {
  const _MachineGatewayRow({
    required this.item,
    required this.latestConfigVersion,
    required this.selected,
    required this.busy,
    required this.onSelect,
    required this.onToggleEnabled,
    required this.onSync,
    required this.onSleepAll,
    required this.onManageDevice,
  });

  final MCPMachineOverviewItem item;
  final int latestConfigVersion;
  final bool selected;
  final bool busy;
  final VoidCallback onSelect;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback onSync;
  final VoidCallback onSleepAll;
  final VoidCallback onManageDevice;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final sum = item.summary;
    final outdatedConfig =
        item.online && sum.configVersion > 0 && sum.configVersion < latestConfigVersion;

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      onTap: onSelect,
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: selected ? c.surfaceSubtle.withValues(alpha: 0.7) : Colors.transparent,
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                OnlineDot(online: item.online, size: 8),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              item.machineName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          McpGatewayStatePill(state: sum.state),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          platformDisplayName(item.platform),
                          if (sum.listenAddr.isNotEmpty) sum.listenAddr,
                          if (sum.configVersion > 0) 'v${sum.configVersion}',
                        ].join(' · '),
                        style: qingyaMonoStyle(
                          size: 11.5,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch.adaptive(
                  value: sum.enabled,
                  onChanged: busy ? null : onToggleEnabled,
                ),
              ],
            ),
            if (sum.lastError.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                sum.lastError,
                style: TextStyle(fontSize: 11.5, color: c.confirm),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                McpTagPill(
                  label: '${sum.activeSessions} 活跃会话',
                  color: sum.activeSessions > 0 ? c.primary : c.textSecondary,
                  background:
                      sum.activeSessions > 0 ? c.primarySoft : c.surfaceSubtle,
                ),
                McpTagPill(
                  label:
                      '运行 ${sum.runningUpstreams} / 休眠 ${sum.sleepingUpstreams} / 共 ${sum.upstreamCount}',
                  color: c.textSecondary,
                  background: c.surfaceSubtle,
                ),
                if (sum.estimatedTokens > 0)
                  McpTagPill(
                    label:
                        '${sum.exposedTools} 工具 · ~${formatTokens(sum.estimatedTokens)} tok',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                  ),
                if (sum.totalMemoryBytes > 0)
                  McpTagPill(
                    label: '内存 ${formatMemoryBytes(sum.totalMemoryBytes)}',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                  ),
                if (outdatedConfig)
                  McpTagPill(
                    label: '待同步至 v$latestConfigVersion',
                    color: c.working,
                    background: c.workingSoft,
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              children: [
                TextButton.icon(
                  onPressed: (!item.online || busy) ? null : onSync,
                  icon: const Icon(Icons.sync_rounded, size: 15),
                  label: const Text('立即同步', style: TextStyle(fontSize: 12)),
                ),
                TextButton.icon(
                  onPressed: (!item.online || busy) ? null : onSleepAll,
                  icon: const Icon(Icons.bedtime_outlined, size: 15),
                  label: const Text('一键休眠', style: TextStyle(fontSize: 12)),
                ),
                FilledButton.tonal(
                  onPressed: onManageDevice,
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    minimumSize: const Size(0, 32),
                  ),
                  child: const Text('覆写与托管 ›', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ActiveSessionRow extends StatelessWidget {
  const _ActiveSessionRow({
    required this.session,
    this.onFlushOne,
  });

  final MCPActiveSession session;
  final VoidCallback? onFlushOne;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      children: [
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
                    session.clientName.isNotEmpty
                        ? session.clientName
                        : mcpClientDisplayName(session.clientKind),
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                  McpTagPill(
                    label: session.autoMode
                        ? (session.projectId.isNotEmpty
                            ? '自动路由 · ${session.projectId}'
                            : '自动路由')
                        : '项目隔离 · ${session.projectId}',
                    color: c.primary,
                    background: c.primarySoft,
                  ),
                  if (session.pendingSync)
                    McpTagPill(
                      label: '待同步',
                      color: c.working,
                      background: c.workingSoft,
                    ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                [
                  if (session.tokenName.isNotEmpty)
                    '令牌 ${session.tokenName} (${session.tokenSuffix})',
                  '${session.toolCount} 工具',
                  'v${session.configVersion}',
                  if (session.inFlightCalls > 0)
                    '${session.inFlightCalls} 调用进行中',
                  '活跃于 ${formatRelativeTime(session.lastActiveAt, empty: '刚刚')}',
                ].join(' · '),
                style: TextStyle(fontSize: 11.5, color: c.textTertiary),
              ),
            ],
          ),
        ),
        if (onFlushOne != null)
          TextButton(
            onPressed: onFlushOne,
            child: const Text('推送更新', style: TextStyle(fontSize: 12)),
          ),
      ],
    );
  }
}
