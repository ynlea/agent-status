import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/history_repository.dart';
import '../../data/repo/release_provider.dart';
import '../../data/repo/session_history_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/activity_timeline_card.dart';
import '../widgets/charts/donut_distribution_chart.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/command_palette.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/empty_state.dart';
import '../widgets/session_card.dart';
import 'session_detail_page.dart';

/// 总览仪表盘（v3 今日驾驶舱）：
/// - 条件告警条（仅存在待确认会话时出现）
/// - 4 格核心 KPI（含设备可升级提示、实时活跃、今日用量与今日费用）
/// - 主视觉双栏：今日按小时趋势 + 今日 26 渠道真实用量分布（点击渠道直达历史会话）
/// - 底部双栏：近 7 天热门历史会话紧凑表 + 实时活跃与状态动态切换面板
class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  int _mobileChartTab = 0; // 0: 渠道消耗, 1: 今日趋势
  int? _livePanelTab; // null=自动（有活跃会话看活跃，否则看动态）; 0=活跃, 1=动态

  Future<void> _refreshAll() async {
    await Future.wait([
      ref.read(statusRepositoryProvider.notifier).refresh(),
      ref.read(historyRepositoryProvider.notifier).refresh(),
    ]);
    ref.invalidate(todayOverviewUsageProvider);
    ref.invalidate(latestReleaseProvider);
  }

  void _openSessionById(
    BuildContext context, {
    required String machineId,
    required String agent,
    required String sessionId,
    required String title,
  }) {
    if (isWideLayout(context)) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: title,
          child: SessionDetailPage(
            machineId: machineId,
            agent: agent,
            sessionId: sessionId,
            embedded: true,
          ),
        ),
      );
    } else {
      context.push(
        '/sessions/${Uri.encodeComponent(machineId)}/${Uri.encodeComponent(agent)}/${Uri.encodeComponent(sessionId)}',
      );
    }
  }

  void _openSession(BuildContext context, Session s) {
    _openSessionById(
      context,
      machineId: s.machineId,
      agent: s.agent,
      sessionId: s.sessionId,
      title: s.title,
    );
  }

  void _openHistoryEntry(BuildContext context, HistoryEntry e) {
    _openSessionById(
      context,
      machineId: e.machineId,
      agent: e.agent,
      sessionId: e.sessionId,
      title: e.displayName.isNotEmpty ? e.displayName : e.sessionId,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final viewport = viewportOf(context);
    final wide = viewport != QingyaViewport.compact;
    final expanded = viewport == QingyaViewport.expanded;

    final status = ref.watch(statusRepositoryProvider);
    final history = ref.watch(historyRepositoryProvider);
    final todayAsync = ref.watch(todayOverviewUsageProvider);
    final latestRel = ref.watch(latestReleaseProvider).valueOrNull;

    final machines = status.machines;
    final onlineMachines = machines.where((m) => m.online).length;
    final outdatedCount = latestRel == null
        ? 0
        : machines
            .where(
              (m) =>
                  m.online &&
                  isMonitorVersionOutdated(m.version, latestRel.tag),
            )
            .length;

    final rootSessions = status.sessions.where((s) => s.isRoot).toList();
    final activeSessions = status.activeSessions;
    final confirmSessions = activeSessions
        .where((s) => s.state == SessionState.confirm)
        .toList();
    final confirmCount = confirmSessions.length;
    final workingCount =
        activeSessions.where((s) => s.state == SessionState.working).length;
    final doneCount =
        activeSessions.where((s) => s.state == SessionState.done).length;
    final idleCount =
        rootSessions.where((s) => s.state == SessionState.idle).length;

    final childCountByParent = <String, int>{};
    for (final s in status.sessions) {
      if (s.parentSessionId.isNotEmpty) {
        final key = '${s.machineId}|${s.agent}|${s.parentSessionId}';
        childCountByParent[key] = (childCountByParent[key] ?? 0) + 1;
      }
    }

    final todayData = todayAsync.valueOrNull;
    final todayMetrics = todayData?.summary.metrics;
    final todayQuery = const UsageQueryState(preset: UsageRangePreset.today);
    final trendPoints = buildUsageTrendPoints(
      trend: todayData?.hourlyTrend,
      agentTrend: todayData?.hourlyByAgent,
      byHour: true,
      bucketed: false,
      slots: todayQuery.trendSlots(),
    );

    // 今日全 26 渠道真实用量分布（替代旧版仅实时钩子状态分布）
    final agentGroups =
        todayData?.byAgent?.groups ?? const <UsageBreakdownGroup>[];
    final sortedAgentGroups = [...agentGroups]
      ..sort((a, b) => b.metrics.realUsage.compareTo(a.metrics.realUsage));
    final totalAgentUsage = sortedAgentGroups.fold<int>(
      0,
      (acc, g) => acc + g.metrics.realUsage,
    );
    final agentSlices = <DonutSlice>[];
    for (final g in sortedAgentGroups.take(5)) {
      if (g.metrics.realUsage <= 0) continue;
      agentSlices.add(
        DonutSlice(
          key: g.key,
          label: agentDisplayName(g.key),
          value: g.metrics.realUsage.toDouble(),
          color: c.agentColor(g.key),
          formattedValue: formatTokens(g.metrics.realUsage, empty: '0'),
        ),
      );
    }
    if (sortedAgentGroups.length > 5) {
      final restSum = sortedAgentGroups
          .skip(5)
          .fold<int>(0, (acc, g) => acc + g.metrics.realUsage);
      if (restSum > 0) {
        agentSlices.add(
          DonutSlice(
            key: '__other__',
            label: '其他 (${sortedAgentGroups.length - 5})',
            value: restSum.toDouble(),
            color: c.idle,
            formattedValue: formatTokens(restSum, empty: '0'),
          ),
        );
      }
    }

    final topSessions = todayData?.topSessions ?? const <SessionHistoryItem>[];

    final tokenSpark = [
      for (final p in trendPoints) p.metrics.realUsage.toDouble(),
    ];
    final costSpark = [
      for (final p in trendPoints) p.metrics.estimatedCostUsd ?? 0.0,
    ];
    final eventSpark = [
      for (final p in trendPoints) p.metrics.eventCount.toDouble(),
    ];

    final kpiCards = <Widget>[
      KpiMetricCard(
        label: '在线设备',
        value: '$onlineMachines / ${machines.length}',
        icon: Icons.dns_outlined,
        accent: c.online,
        badge: outdatedCount > 0 ? '$outdatedCount 可升级' : null,
        badgeColor: c.working,
        badgeBg: c.workingSoft,
        progress: machines.isEmpty ? 0 : onlineMachines / machines.length,
        subtext: machines.isEmpty
            ? '等待设备配对接入'
            : (onlineMachines == machines.length
                ? '全部节点在线'
                : '${machines.length - onlineMachines} 台离线'),
        onTap: () => context.go('/devices'),
      ),
      KpiMetricCard(
        label: '实时活跃',
        value: '${activeSessions.length}',
        icon: Icons.bolt_rounded,
        accent: confirmCount > 0 ? c.confirm : c.working,
        badge: confirmCount > 0 ? '$confirmCount 待确认' : '$workingCount 工作中',
        badgeColor: confirmCount > 0 ? c.confirm : c.working,
        badgeBg: confirmCount > 0 ? c.confirmSoft : c.workingSoft,
        sparkline: eventSpark,
        sparklineAsBar: true,
        subtext: '已完成 $doneCount · 空闲 $idleCount',
        onTap: () {
          ref.read(sessionsPreferHistoryProvider.notifier).state = false;
          context.go('/sessions');
        },
      ),
      KpiMetricCard(
        label: '今日用量',
        value: todayMetrics == null
            ? '—'
            : formatTokens(todayMetrics.realUsage, empty: '0'),
        icon: Icons.toll_rounded,
        accent: c.primary,
        badge: todayMetrics?.cacheHitRate == null
            ? null
            : '命中 ${formatPercent(todayMetrics!.cacheHitRate)}',
        badgeColor: c.done,
        badgeBg: c.doneSoft,
        sparkline: tokenSpark,
        subtext: todayMetrics == null
            ? '加载中…'
            : '入 ${formatTokens(todayMetrics.inputTokens, empty: '0')} · 出 ${formatTokens(todayMetrics.outputTotal, empty: '0')}',
        onTap: () => context.go('/usage'),
      ),
      KpiMetricCard(
        label: '今日费用',
        value: todayMetrics == null
            ? '—'
            : formatUsd(todayMetrics.estimatedCostUsd,
                priced: todayMetrics.priced),
        icon: Icons.payments_outlined,
        accent: c.agentOpencode,
        sparkline: costSpark,
        subtext: todayMetrics == null
            ? '实报优先 + 公开价估算'
            : '${todayMetrics.eventCount} 次调用事件',
        onTap: () => context.go('/usage'),
      ),
    ];

    Widget agentDistributionCard({bool expandHeight = false}) => DashboardCard(
          title: '今日渠道分布',
          subtitle: sortedAgentGroups.isEmpty
              ? '覆盖全 26 个本地代理渠道'
              : '今日活跃 ${sortedAgentGroups.length} 个渠道 · 点击直达历史会话',
          expandChild: expandHeight,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: expandHeight ? MainAxisSize.max : MainAxisSize.min,
            children: [
              if (expandHeight)
                Expanded(
                  child: Center(
                    child: DonutDistributionChart(
                      slices: agentSlices,
                      centerTitle: '今日用量',
                      centerValue: formatTokens(totalAgentUsage, empty: '0'),
                      size: 148,
                      emptyText: '今日暂无代理消耗',
                    ),
                  ),
                )
              else
                DonutDistributionChart(
                  slices: agentSlices,
                  centerTitle: '今日用量',
                  centerValue: formatTokens(totalAgentUsage, empty: '0'),
                  size: 132,
                  emptyText: '今日暂无代理消耗',
                ),
              if (sortedAgentGroups.isNotEmpty) ...[
                const SizedBox(height: 10),
                Divider(height: 1, color: c.divider),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final g in sortedAgentGroups.take(6))
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () => navigateToFilteredHistory(
                          context,
                          ref,
                          agent: g.key,
                          range: SessionHistoryRange.today,
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: c.surfaceSubtle,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: c.border),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: c.agentColor(g.key),
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 5),
                              Text(
                                agentDisplayName(g.key),
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                              const SizedBox(width: 5),
                              Text(
                                formatTokens(g.metrics.realUsage, empty: '0'),
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: c.textTertiary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        );

    Widget trendCard({double height = 228, bool expandHeight = false}) =>
        UsageTrendChartCard(
          title: '今日按小时消耗',
          subtitle: '本地时间 00:00 至今 · 支持按渠道堆叠与缩放',
          points: trendPoints,
          height: height,
          allowControls: wide,
          expandHeight: expandHeight,
        );

    Widget recentTopSessionsCard() => DashboardCard(
          title: '近 7 天高消耗会话',
          subtitle: topSessions.isEmpty
              ? '历史会话入库后自动排行展示'
              : '主子代理已自动归并 · 点击行查看统计详情',
          trailing: TextButton(
            onPressed: () {
              ref.read(sessionsPreferHistoryProvider.notifier).state = true;
              context.go('/sessions');
            },
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('全部历史 →'),
          ),
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
          child: topSessions.isEmpty
              ? const EmptyState(
                  compact: true,
                  icon: Icons.history_rounded,
                  title: '近 7 天暂无历史会话',
                  subtitle: '监测端同步本地代理日志后将自动出现在这里',
                )
              : Column(
                  children: [
                    for (var i = 0; i < topSessions.length; i++) ...[
                      if (i > 0) Divider(height: 1, color: c.divider),
                      _HomeCompactSessionRow(
                        item: topSessions[i],
                        onTap: () => _openSessionById(
                          context,
                          machineId: topSessions[i].machineId,
                          agent: topSessions[i].agent,
                          sessionId: topSessions[i].sessionId,
                          title: topSessions[i].title.isNotEmpty
                              ? topSessions[i].title
                              : topSessions[i].sessionId,
                        ),
                      ),
                    ],
                  ],
                ),
        );

    final effectiveLiveTab =
        _livePanelTab ?? (activeSessions.isNotEmpty ? 0 : 1);

    Widget liveAndTimelineCard() => DashboardCard(
          title: effectiveLiveTab == 0 ? '实时活跃会话' : '状态流转记录',
          subtitle: effectiveLiveTab == 0
              ? (activeSessions.isEmpty
                  ? '目前没有进行中的实时钩子任务'
                  : '按紧急度排序，共 ${activeSessions.length} 个')
              : '最近 ${history.entries.length} 条状态变更',
          trailing: SegmentedToggle<int>(
            compact: true,
            value: effectiveLiveTab,
            options: [
              (0, '活跃(${activeSessions.length})'),
              (1, '动态'),
            ],
            onChanged: (v) => setState(() => _livePanelTab = v),
          ),
          child: effectiveLiveTab == 0
              ? (activeSessions.isEmpty
                  ? const EmptyState(
                      compact: true,
                      icon: Icons.bolt_outlined,
                      title: '当前没有活跃会话',
                      subtitle: '待确认或运行中的实时任务会第一时间出现在这里',
                    )
                  : Column(
                      children: [
                        for (var i = 0;
                            i < activeSessions.take(5).length;
                            i++) ...[
                          if (i > 0) const SizedBox(height: 8),
                          SessionCard(
                            session: activeSessions[i],
                            compact: true,
                            subagentCount: childCountByParent[
                                    '${activeSessions[i].machineId}|${activeSessions[i].agent}|${activeSessions[i].sessionId}'] ??
                                0,
                            onTap: () =>
                                _openSession(context, activeSessions[i]),
                          ),
                        ],
                      ],
                    ))
              : ActivityTimelineCard(
                  entries: history.entries,
                  maxItems: wide ? 7 : 5,
                  compact: true,
                  embedded: true,
                  onTapEntry: (e) => _openHistoryEntry(context, e),
                ),
        );

    final content = ListView(
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(
        wide ? 22 : 14,
        wide ? 16 : 10,
        wide ? 22 : 14,
        28,
      ),
      children: [
        PageTopBar(
          title: '总览',
          subtitle: wide ? '26 渠道今日用量驾驶舱、活跃告警与多设备状态' : null,
          connected: status.connected,
          loading: status.loading,
          onRefresh: _refreshAll,
          trailing: !wide
              ? IconButton(
                  tooltip: '快捷搜索',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => unawaited(
                    showQingyaCommandPalette(context, ref),
                  ),
                  icon: Icon(
                    Icons.search_rounded,
                    size: 19,
                    color: c.textSecondary,
                  ),
                )
              : null,
        ),
        if (status.error != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: c.confirmSoft,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.confirm.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                Icon(Icons.error_outline_rounded, size: 16, color: c.confirm),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    status.error!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: c.confirm),
                  ),
                ),
              ],
            ),
          ),
        ],
        // 条件置顶告警横带：仅在存在待确认实时任务时出现
        if (confirmCount > 0) ...[
          const SizedBox(height: 12),
          Material(
            color: c.confirmSoft,
            borderRadius: BorderRadius.circular(9),
            child: InkWell(
              borderRadius: BorderRadius.circular(9),
              onTap: () => _openSession(context, confirmSessions.first),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: c.confirm.withValues(alpha: 0.35)),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: c.confirm,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 9),
                    Text(
                      '$confirmCount 个会话待确认',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: c.confirm,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '${confirmSessions.first.machineName ?? confirmSessions.first.machineId} · ${confirmSessions.first.title}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '立即查看 →',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: c.confirm,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
        const SizedBox(height: 14),
        // 4 格核心 KPI
        if (expanded)
          SizedBox(
            height: 116,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < kpiCards.length; i++) ...[
                  if (i > 0) const SizedBox(width: 12),
                  Expanded(child: kpiCards[i]),
                ],
              ],
            ),
          )
        else
          Column(
            children: [
              SizedBox(
                height: 110,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: kpiCards[0]),
                    const SizedBox(width: 10),
                    Expanded(child: kpiCards[1]),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: 110,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: kpiCards[2]),
                    const SizedBox(width: 10),
                    Expanded(child: kpiCards[3]),
                  ],
                ),
              ),
            ],
          ),
        const SizedBox(height: 14),
        if (expanded) ...[
          SizedBox(
            height: 376,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: 7, child: trendCard(expandHeight: true)),
                const SizedBox(width: 14),
                Expanded(
                  flex: 5,
                  child: agentDistributionCard(expandHeight: true),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: 7, child: recentTopSessionsCard()),
                const SizedBox(width: 14),
                Expanded(flex: 5, child: liveAndTimelineCard()),
              ],
            ),
          ),
        ] else if (wide) ...[
          trendCard(height: 220),
          const SizedBox(height: 12),
          agentDistributionCard(),
          const SizedBox(height: 12),
          recentTopSessionsCard(),
          const SizedBox(height: 12),
          liveAndTimelineCard(),
        ] else ...[
          DashboardCard(
            title: _mobileChartTab == 0 ? '今日渠道分布' : '今日消耗趋势',
            trailing: SegmentedToggle<int>(
              compact: true,
              value: _mobileChartTab,
              options: const [(0, '渠道'), (1, '趋势')],
              onChanged: (v) => setState(() => _mobileChartTab = v),
            ),
            padding: const EdgeInsets.all(14),
            child: _mobileChartTab == 0
                ? DonutDistributionChart(
                    slices: agentSlices,
                    centerTitle: '今日',
                    centerValue: formatTokens(totalAgentUsage, empty: '0'),
                    size: 116,
                    emptyText: '今日暂无代理消耗',
                  )
                : MiniTrendChart(
                    labels: [for (final p in trendPoints) p.label],
                    values: [
                      for (final p in trendPoints)
                        p.metrics.realUsage.toDouble(),
                    ],
                    valueFormatter: (v) => formatTokens(v.round(), empty: '0'),
                    height: 132,
                  ),
          ),
          const SizedBox(height: 12),
          recentTopSessionsCard(),
          const SizedBox(height: 12),
          liveAndTimelineCard(),
        ],
      ],
    );

    final body = wide
        ? Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1400),
              child: content,
            ),
          )
        : RefreshIndicator(
            color: c.primary,
            onRefresh: _refreshAll,
            child: content,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(bottom: false, child: body),
    );
  }
}

class _HomeCompactSessionRow extends StatelessWidget {
  const _HomeCompactSessionRow({
    required this.item,
    required this.onTap,
  });

  final SessionHistoryItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceHover.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
          child: Row(
            children: [
              AgentBadge(agent: item.agent, compact: true),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      item.title.isNotEmpty ? item.title : item.sessionId,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        item.machineName.isNotEmpty
                            ? item.machineName
                            : item.machineId,
                        if (item.durationSec > 0)
                          formatDurationSeconds(item.durationSec),
                        if (item.subagentCount > 0) '+${item.subagentCount} 子代理',
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    formatTokens(item.metrics.realUsage, empty: '0'),
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  Text(
                    formatUsd(
                      item.metrics.estimatedCostUsd,
                      priced: item.metrics.priced,
                    ),
                    style: TextStyle(
                      fontSize: 10.5,
                      color: c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
