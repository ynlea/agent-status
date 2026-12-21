import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/usage_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';
import 'mcp_call_detail_sheet.dart';
import 'mcp_common_widgets.dart';
import 'mcp_session_detail_sheet.dart';

/// 升级前检查设备的活跃 MCP 会话，若存在活跃会话则生成平滑排空确认提示文案。
String mcpUpgradeDrainWarningText(List<Machine> machines) {
  final activeMachines = [
    for (final m in machines)
      if ((m.mcpGateway?.activeSessions ?? 0) > 0) m,
  ];
  if (activeMachines.isEmpty) return '';
  if (activeMachines.length == 1) {
    final m = activeMachines.first;
    final n = m.mcpGateway!.activeSessions;
    return '\n\n⚠️ 网关排空提醒：${m.machineName} 当前有 $n 个活跃 MCP 会话，升级前将等待正在执行的工具调用完成（最多 15 秒）后再平滑重启。';
  }
  final total = activeMachines.fold<int>(
    0,
    (sum, m) => sum + (m.mcpGateway?.activeSessions ?? 0),
  );
  return '\n\n⚠️ 网关排空提醒：所选设备中共有 ${activeMachines.length} 台存在 $total 个活跃 MCP 会话，升级前将优雅排空在途调用（最多 15 秒）后再重启。';
}

/// 设备卡片/表格行内的紧凑 MCP 网关状态徽章（可点击直达 `/gateway?machine=<id>`）。
class DeviceMcpGatewayBadge extends ConsumerWidget {
  const DeviceMcpGatewayBadge({
    super.key,
    required this.machine,
    this.compact = false,
  });

  final Machine machine;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final gw = machine.mcpGateway;
    if (gw == null || (!gw.enabled && gw.state.isEmpty)) {
      return const SizedBox.shrink();
    }
    final c = context.qingya;
    final (Color fg, Color bg) = switch (gw.state) {
      kMCPGatewayStateRunning => (c.done, c.doneSoft),
      kMCPGatewayStateDraining => (c.working, c.workingSoft),
      kMCPGatewayStatePortConflict || kMCPGatewayStateError => (
          c.confirm,
          c.confirmSoft,
        ),
      _ => (c.textTertiary, c.surfaceSubtle),
    };

    final parts = <String>[
      if (gw.isRunning && gw.listenAddr.isNotEmpty)
        'MCP :${gw.listenAddr.split(':').last}'
      else
        'MCP ${mcpGatewayStateLabel(gw.state)}',
      if (gw.activeSessions > 0) '${gw.activeSessions}会话',
      if (!compact && gw.estimatedTokens > 0)
        '~${formatTokens(gw.estimatedTokens)}',
      if (!compact && gw.totalMemoryBytes > 0)
        formatMemoryBytes(gw.totalMemoryBytes),
    ];

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      onTap: () => navigateToMcpGateway(
        context,
        ref,
        machineId: machine.machineId,
        tabIndex: kMcpTabRouting,
      ),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.hub_rounded, size: 12, color: fg),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                parts.join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: fg,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 设备详情页中的 MCP 网关摘要卡片，带直达单机覆写与休眠管理按钮。
class DeviceMcpGatewayCard extends ConsumerWidget {
  const DeviceMcpGatewayCard({
    super.key,
    required this.machine,
  });

  final Machine machine;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final gw = machine.mcpGateway;
    final String subtitle;
    if (gw == null) {
      subtitle = '监测端尚未上报网关状态';
    } else if (gw.hasPortConflict) {
      subtitle =
          '端口冲突：${gw.listenAddr.isNotEmpty ? gw.listenAddr : '默认监听地址'} · 打开网关管理修改单机端口';
    } else if (gw.listenAddr.isNotEmpty) {
      subtitle = '${gw.listenAddr} · 配置 v${gw.configVersion}';
    } else {
      subtitle = mcpGatewayStateLabel(gw.state);
    }

    return DashboardCard(
      title: 'MCP 本地网关',
      subtitle: subtitle,
      trailing: TextButton.icon(
        onPressed: () {
          final stack = QingyaDrawerStack.maybeOf(context);
          if (stack != null) stack.closeAll();
          navigateToMcpGateway(
            context,
            ref,
            machineId: machine.machineId,
            tabIndex: kMcpTabRouting,
          );
        },
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          minimumSize: const Size(0, 30),
        ),
        icon: const Icon(Icons.hub_outlined, size: 15),
        label: Text(
          gw?.hasPortConflict == true ? '修改端口 ›' : '管理网关 ›',
          style: const TextStyle(fontSize: 12),
        ),
      ),
      child: gw == null
          ? Text(
              '升级至新版监测端或前往网关页启用本机 MCP 网关。',
              style: TextStyle(fontSize: 12.5, color: c.textTertiary),
            )
          : Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                McpGatewayStatePill(state: gw.state),
                if (gw.hasPortConflict)
                  McpTagPill(
                    label: gw.lastError.isNotEmpty
                        ? '端口冲突 · ${gw.lastError}'
                        : '端口冲突 · 修改单机监听端口',
                    color: c.confirm,
                    background: c.confirmSoft,
                  ),
                McpTagPill(
                  label: '${gw.activeSessions} 活跃会话',
                  color: gw.activeSessions > 0 ? c.primary : c.textSecondary,
                  background:
                      gw.activeSessions > 0 ? c.primarySoft : c.surfaceSubtle,
                ),
                McpTagPill(
                  label:
                      '服务 ${gw.runningUpstreams}/${gw.upstreamCount}（休眠 ${gw.sleepingUpstreams}）',
                  color: c.textSecondary,
                  background: c.surfaceSubtle,
                ),
                if (gw.estimatedTokens > 0)
                  McpTagPill(
                    label:
                        '${gw.exposedTools} 工具 · ~${formatTokens(gw.estimatedTokens)} tok',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                  ),
                if (gw.totalMemoryBytes > 0)
                  McpTagPill(
                    label: '内存 ${formatMemoryBytes(gw.totalMemoryBytes)}',
                    color: c.textSecondary,
                    background: c.surfaceSubtle,
                  ),
              ],
            ),
    );
  }
}

/// 会话详情页中的 MCP 网关联动卡片：
/// - 只要关联了活跃网关连接或产生过工具调用即展示（合并在同一张卡内，避免卡片碎片化）
/// - 0 次调用但已接入网关时展示实时连接状态与「实时路由 ›」入口；两者皆无时静默隐藏
class SessionMcpCallsCard extends ConsumerWidget {
  const SessionMcpCallsCard({
    super.key,
    required this.machineId,
    required this.sessionId,
  });

  final String machineId;
  final String sessionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final asyncData = ref.watch(
      sessionMcpLinkageProvider(
        SessionMcpLinkageKey(machineId: machineId, sessionId: sessionId),
      ),
    );
    final data = asyncData.valueOrNull;

    // 同步叠加内存中已加载的实时网关快照，保证活跃连接状态即时更新
    final gwState = ref.watch(mcpGatewayRepositoryProvider);
    final liveDetail = gwState.detailFor(machineId);
    final seenConnIds = <String>{};
    final activeConnections = <MCPActiveSession>[
      if (liveDetail != null)
        for (final s in liveDetail.activeSessions)
          if ((s.agentSessionId == sessionId || s.sessionId == sessionId) &&
              seenConnIds.add(s.sessionId))
            s,
      for (final s in data?.activeSessions ?? const <MCPActiveSession>[])
        if (seenConnIds.add(s.sessionId)) s,
    ];

    final hasCalls = data != null && data.hasCalls;
    final hasActiveConnections = activeConnections.isNotEmpty;
    if (!hasCalls && !hasActiveConnections) return const SizedBox.shrink();

    final c = context.qingya;
    final counts = data?.analytics.counts ?? const MCPCallStatusCounts();
    final groups = data?.analytics.groups ?? const <MCPAnalyticsGroup>[];
    final maxCalls = groups.fold<int>(
      1,
      (m, g) => g.callCount > m ? g.callCount : m,
    );
    final totalTools = activeConnections.fold<int>(
      0,
      (best, s) => s.toolCount > best ? s.toolCount : best,
    );
    final connectionGroups = groupSessionMcpConnections(activeConnections);
    final machineName = liveDetail?.machineName ?? '';

    void jumpToGateway(int tabIndex) {
      final stack = QingyaDrawerStack.maybeOf(context);
      if (stack != null) stack.closeAll();
      navigateToMcpGateway(
        context,
        ref,
        machineId: machineId,
        tabIndex: tabIndex,
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: DashboardCard(
        title: hasCalls ? '工具调用分布' : 'MCP 网关连接',
        subtitle: hasCalls
            ? [
                if (hasActiveConnections)
                  '${activeConnections.length} 条活跃连接',
                '共 ${counts.all} 次 MCP 调用',
                '错误率 ${(counts.errorRate * 100).toStringAsFixed(1)}%',
                '均耗 ${formatDurationMs(data.analytics.avgDurationMs)}',
              ].join(' · ')
            : [
                '已接入轻芽网关',
                '${activeConnections.length} 条活跃连接',
                if (totalTools > 0) '$totalTools 个暴露工具',
              ].join(' · '),
        trailing: TextButton(
          onPressed: () =>
              jumpToGateway(hasCalls ? kMcpTabCalls : kMcpTabRouting),
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            minimumSize: Size.zero,
          ),
          child: Text(
            hasCalls ? '网关调用 ›' : '实时路由 ›',
            style: const TextStyle(fontSize: 12),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasActiveConnections) ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final group in connectionGroups)
                    InkWell(
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      onTap: () => unawaited(
                        showMcpSessionDetailSheet(
                          context,
                          machineId: machineId,
                          machineName: machineName,
                          session: group.primary,
                        ),
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          border: Border.all(
                            color: c.hairline.withValues(alpha: 0.65),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            McpStatusDot(
                              color: group.primary.inFlightCalls > 0
                                  ? c.primary
                                  : (group.primary.pendingSync
                                      ? c.working
                                      : c.done),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              group.clientLabel,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              [
                                group.routeLabel,
                                '${group.toolCount} 工具',
                                group.statusLabel,
                              ].join(' · '),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: c.textTertiary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                            if (group.count > 1) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: c.card,
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.pill),
                                  border: Border.all(
                                    color: c.hairline.withValues(alpha: 0.7),
                                  ),
                                ),
                                child: Text(
                                  '×${group.count}',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.textSecondary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(width: 4),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 14,
                              color: c.textTertiary,
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
              if (hasCalls) ...[
                const SizedBox(height: 12),
                Divider(height: 1, color: c.divider),
                const SizedBox(height: 12),
              ] else ...[
                const SizedBox(height: 10),
                Text(
                  '本次对话暂未发起工具调用，触发后将自动在此归集分布与明细。',
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ],
            ],
            if (hasCalls) ...[
              for (var i = 0; i < groups.length && i < 6; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                _ToolBreakdownRow(
                  group: groups[i],
                  maxCalls: maxCalls,
                  color: c.chartSeries[i % c.chartSeries.length],
                ),
              ],
              if (data.calls.items.isNotEmpty) ...[
                const SizedBox(height: 12),
                Divider(height: 1, color: c.divider),
                const SizedBox(height: 8),
                Text(
                  '近期调用（点击查看脱敏明细）',
                  style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                ),
                const SizedBox(height: 6),
                for (final call in data.calls.items.take(4))
                  InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    onTap: () => unawaited(
                      showMcpCallDetailSheet(context, ref, summary: call),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Row(
                        children: [
                          McpCallStatusPill(status: call.status),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              call.toolName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: qingyaMonoStyle(
                                size: 12,
                                color: c.textPrimary,
                                tabular: false,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            formatDurationMs(call.durationMs),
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
              ],
            ],
          ],
        ),
      ),
    );
  }
}

/// 会话详情卡片中按客户端、路由与状态聚合后的 MCP 连接组。
class SessionMcpConnectionGroup {
  const SessionMcpConnectionGroup({
    required this.clientLabel,
    required this.routeLabel,
    required this.statusLabel,
    required this.toolCount,
    required this.sessions,
  });

  final String clientLabel;
  final String routeLabel;
  final String statusLabel;
  final int toolCount;
  final List<MCPActiveSession> sessions;

  int get count => sessions.length;

  /// 代表会话：优先取正在调用中的连接，其次取最近活跃的连接。
  MCPActiveSession get primary => sessions.first;
}

/// 将同一会话下的多条同客户端、同路由、同状态连接折叠为带计数角标的条目，避免重复胶囊铺屏。
List<SessionMcpConnectionGroup> groupSessionMcpConnections(
  List<MCPActiveSession> connections,
) {
  if (connections.isEmpty) return const [];
  final buckets = <String, List<MCPActiveSession>>{};
  final order = <String>[];
  final meta = <String, (String, String, String, int)>{};

  for (final conn in connections) {
    final clientLabel = conn.clientName.isNotEmpty
        ? conn.clientName
        : mcpClientDisplayName(conn.clientKind);
    final routeLabel = conn.projectId.isNotEmpty ? conn.projectId : '全局路由';
    final statusLabel = conn.inFlightCalls > 0
        ? '调用中'
        : (conn.pendingSync ? '待同步' : '已连接');
    final key = '$clientLabel\x00$routeLabel\x00$statusLabel\x00${conn.toolCount}';
    if (!buckets.containsKey(key)) {
      order.add(key);
      buckets[key] = <MCPActiveSession>[];
      meta[key] = (clientLabel, routeLabel, statusLabel, conn.toolCount);
    }
    buckets[key]!.add(conn);
  }

  int compareRecency(MCPActiveSession a, MCPActiveSession b) {
    if (a.inFlightCalls != b.inFlightCalls) {
      return b.inFlightCalls.compareTo(a.inFlightCalls);
    }
    final ta = a.lastActiveAt ?? a.connectedAt;
    final tb = b.lastActiveAt ?? b.connectedAt;
    if (ta != null && tb != null) return tb.compareTo(ta);
    if (tb != null) return 1;
    if (ta != null) return -1;
    return 0;
  }

  final out = <SessionMcpConnectionGroup>[];
  for (final key in order) {
    final list = buckets[key]!..sort(compareRecency);
    final (clientLabel, routeLabel, statusLabel, toolCount) = meta[key]!;
    out.add(
      SessionMcpConnectionGroup(
        clientLabel: clientLabel,
        routeLabel: routeLabel,
        statusLabel: statusLabel,
        toolCount: toolCount,
        sessions: list,
      ),
    );
  }
  return out;
}

/// 用量分析页中的「网关工具调用分布」汇总联动卡片（跟随当前时间窗与设备筛选）。
class UsageMcpSummaryCard extends ConsumerWidget {
  const UsageMcpSummaryCard({
    super.key,
    required this.query,
  });

  final UsageQueryState query;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (from, to) = query.window();
    // 对齐到分钟粒度避免秒级变动反复触发请求
    final fromRounded = DateTime(from.year, from.month, from.day, from.hour, from.minute);
    final toRounded = DateTime(to.year, to.month, to.day, to.hour, to.minute);
    final asyncAnalytics = ref.watch(
      usageMcpAnalyticsProvider(
        UsageMcpAnalyticsKey(
          fromIso: fromRounded.toUtc().toIso8601String(),
          toIso: toRounded.toUtc().toIso8601String(),
          machineId: query.machineId ?? '',
        ),
      ),
    );
    final data = asyncAnalytics.valueOrNull;
    if (data == null || data.counts.all <= 0) {
      return const SizedBox.shrink();
    }

    final c = context.qingya;
    final groups = data.groups;
    final maxCalls = groups.fold<int>(
      1,
      (m, g) => g.callCount > m ? g.callCount : m,
    );

    return DashboardCard(
      title: '网关工具调用分布',
      subtitle:
          '当前时间窗共 ${formatCompactInt(data.counts.all)} 次 MCP 调用 · 成功率 ${((1 - data.counts.errorRate) * 100).toStringAsFixed(1)}% · 均耗 ${formatDurationMs(data.avgDurationMs)}',
      trailing: TextButton(
        onPressed: () => navigateToMcpGateway(
          context,
          ref,
          machineId: query.machineId,
          tabIndex: kMcpTabCalls,
        ),
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          minimumSize: Size.zero,
        ),
        child: const Text('查看全部 ›', style: TextStyle(fontSize: 12)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < groups.length && i < 6; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            _ToolBreakdownRow(
              group: groups[i],
              maxCalls: maxCalls,
              color: c.chartSeries[i % c.chartSeries.length],
            ),
          ],
        ],
      ),
    );
  }
}

class _ToolBreakdownRow extends StatelessWidget {
  const _ToolBreakdownRow({
    required this.group,
    required this.maxCalls,
    required this.color,
  });

  final MCPAnalyticsGroup group;
  final int maxCalls;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final ratio = maxCalls > 0 ? (group.callCount / maxCalls).clamp(0.04, 1.0) : 0.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                group.displayLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: qingyaMonoStyle(
                  size: 12,
                  weight: FontWeight.w500,
                  color: c.textPrimary,
                  tabular: false,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${group.callCount} 次 · ${formatDurationMs(group.avgDurationMs)}',
              style: TextStyle(
                fontSize: 11.5,
                color: c.textSecondary,
                fontFeatures: kTabularFigures,
              ),
            ),
            if (group.errorCount > 0) ...[
              const SizedBox(width: 6),
              Text(
                '错 ${(group.errorRate * 100).toStringAsFixed(0)}%',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: c.confirm,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 5),
        Container(
          height: 4,
          decoration: BoxDecoration(
            color: c.surfaceSubtle,
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
          ),
          clipBehavior: Clip.antiAlias,
          child: Align(
            alignment: Alignment.centerLeft,
            child: FractionallySizedBox(
              widthFactor: ratio,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  gradient: LinearGradient(
                    colors: [
                      color.withValues(alpha: 0.65),
                      color,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
