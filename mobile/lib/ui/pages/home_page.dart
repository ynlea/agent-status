import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/prefs/active_connection.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/quota_repository.dart';
import '../../data/repo/release_provider.dart';
import '../../data/repo/session_history_repository.dart';
import '../../data/repo/sprout_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../domain/sprout_growth.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/device_activity_strip.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/agent_icon.dart';
import '../widgets/common/auto_refresh_control.dart';
import '../widgets/common/command_palette.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/home_sprout_badge.dart';
import '../widgets/common/interactive_stat_tiles.dart';
import '../widgets/common/liquid_nav_bar.dart';
import '../widgets/common/recent_sessions_card.dart';
import '../widgets/common/skeleton.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/empty_state.dart';
import '../widgets/quota_section.dart';
import 'devices_page.dart';
import 'session_detail_page.dart';

/// 今日总览：
/// - 专注今日数据概览（核心指标、今日小时趋势、渠道消耗分布与近期动态）
/// - 仅在存在待确认任务时于顶部浮现轻量提醒条，实时会话集中于「会话」页查看
class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  final _scrollCtrl = QingyaScrollController();
  int _mobileChartTab = 0; // 0: 渠道分布, 1: 今日趋势

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        ref.read(sessionHistoryRepositoryProvider.notifier).ensureLoaded(),
      );
    });
  }

  Future<void> _refreshAll() async {
    await Future.wait([
      ref.read(statusRepositoryProvider.notifier).refresh(),
      ref.read(sessionHistoryRepositoryProvider.notifier).refresh(),
      ref.read(quotaRepositoryProvider.notifier).refresh(silent: true),
      ref.read(todayOverviewUsageProvider.notifier).refresh(),
    ]);
    if (!ref.read(activeConnectionProvider).isLocalMode) {
      ref.invalidate(latestReleaseProvider);
    }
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

  void _openRecentSession(BuildContext context, RecentSessionRowData item) {
    _openSessionById(
      context,
      machineId: item.machineId,
      agent: item.agent,
      sessionId: item.sessionId,
      title: item.title,
    );
  }

  void _openDevice(BuildContext context, Machine machine) {
    if (isWideLayout(context)) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: machine.machineName,
          child: DeviceDetailPage(
            machineId: machine.machineId,
            embedded: true,
          ),
        ),
      );
    } else {
      context.push('/device/${Uri.encodeComponent(machine.machineId)}');
    }
  }

  ({String text, int trend})? _pctDelta(num? curr, num? prev) {
    if (curr == null || prev == null || prev <= 0) return null;
    final pct = ((curr - prev) / prev * 100).round();
    if (pct == 0) return (text: '0%', trend: 0);
    return (text: '${pct > 0 ? '+' : ''}$pct%', trend: pct > 0 ? 1 : -1);
  }

  @override
  Widget build(BuildContext context) {
    return ShellFreezeConsumer(builder: _buildContent);
  }

  Widget _buildContent(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final viewport = viewportOf(context);
    final wide = viewport.isWide;
    final expanded = viewport.isExpanded;
    final ultraWide = viewport.isUltraWide;
    final screenHeight = MediaQuery.sizeOf(context).height;
    final hPad = qingyaHorizontalPadding(context);
    final heroRowHeight = ultraWide
        ? ((screenHeight - 280) * 0.50).clamp(400.0, 520.0)
        : 380.0;
    final bottomRowHeight = ultraWide
        ? ((screenHeight - 280) * 0.46).clamp(360.0, 480.0)
        : 332.0;

    final conn = ref.watch(activeConnectionProvider);
    final status = ref.watch(statusRepositoryProvider);
    final sessionHistory = ref.watch(sessionHistoryRepositoryProvider);
    final todayAsync = ref.watch(todayOverviewUsageProvider);
    final latestRel =
        conn.isLocalMode ? null : ref.watch(latestReleaseProvider).valueOrNull;
    final sproutEnabled = ref.watch(
      settingsProvider.select((s) => s.islandSproutEnabled),
    );
    final gardenSnap =
        sproutEnabled ? ref.watch(sproutGardenProvider).valueOrNull : null;
    final celebration =
        sproutEnabled ? ref.watch(sproutCelebrationProvider) : null;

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

    final activeSessions = status.activeSessions;
    final confirmSessions = activeSessions
        .where((s) => s.state == SessionState.confirm)
        .toList();
    final confirmCount = confirmSessions.length;
    final workingCount =
        activeSessions.where((s) => s.state == SessionState.working).length;
    final doneCount =
        activeSessions.where((s) => s.state == SessionState.done).length;

    final todayData = todayAsync.valueOrNull;
    final isTodayLoading = todayAsync.isLoading && todayData == null;
    final isColdLoading = status.loading &&
        status.machines.isEmpty &&
        status.sessions.isEmpty &&
        todayData == null;
    final todayMetrics = todayData?.summary.metrics;
    final yesterdayMetrics = todayData?.yesterdaySummary?.metrics;
    // 与桌面灵动岛共用同一成长公式：优先采用今日明细指标，缺失时回退活跃会话用量。
    final sproutTokens = todayMetrics?.realUsage ??
        status.sessions.fold<int>(0, (sum, s) => sum + (s.realUsage ?? 0));
    final todaySpecimen = gardenSnap?.todaySpecimen;
    final liveComputedScore = computeSproutWeightedScore(
      metrics: todayMetrics,
      fallbackTotalTokens: sproutTokens,
      fallbackEvents: todayMetrics?.eventCount ?? 0,
      sessionCount: doneCount,
      hasActiveActivity: workingCount > 0 || confirmCount > 0 || doneCount > 0,
    );
    final mergedSproutScore = todaySpecimen != null && todaySpecimen.score > liveComputedScore
        ? todaySpecimen.score
        : liveComputedScore;
    final sproutGrowth = SproutGrowthState.compute(
      connected: status.connected,
      confirmCount: confirmCount,
      workingCount: workingCount,
      doneCount: doneCount,
      todayTokens: sproutTokens,
      todayEvents: todayMetrics?.eventCount ?? 0,
      todayMetrics: todayMetrics,
      scoreOverride: mergedSproutScore,
      variety: todaySpecimen?.variety,
      equippedPot: gardenSnap?.profile.equippedPot ?? SproutPot.terracotta,
    );
    const todayQuery = UsageQueryState(preset: UsageRangePreset.today);
    final trendPoints = buildUsageTrendPoints(
      trend: todayData?.hourlyTrend,
      agentTrend: todayData?.hourlyByAgent,
      byHour: true,
      bucketed: false,
      slots: todayQuery.trendSlots(),
    );

    final sparkLabels = [for (final p in trendPoints) p.label];
    final tokenSpark = [
      for (final p in trendPoints) p.metrics.realUsage.toDouble(),
    ];
    final costSpark = [
      for (final p in trendPoints) p.metrics.estimatedCostUsd ?? 0.0,
    ];
    final eventSpark = [
      for (final p in trendPoints) p.metrics.eventCount.toDouble(),
    ];

    final todayMachineMap = <String, UsageMetrics>{
      for (final g
          in todayData?.byMachine?.groups ?? const <UsageBreakdownGroup>[])
        g.key: g.metrics,
    };
    final machineHourly12 =
        todayData?.machineHourly12 ?? const <String, List<int>>{};
    final nowHour = DateTime.now();
    final endHour =
        DateTime(nowHour.year, nowHour.month, nowHour.day, nowHour.hour);
    final machineSparkLabels = [
      for (var i = 0; i < 12; i++)
        '${endHour.subtract(Duration(hours: 11 - i)).hour.toString().padLeft(2, '0')}:00',
    ];
    final activeMachineSpark = [
      for (var i = 0; i < 12; i++)
        machineHourly12.values
            .where((buckets) => i < buckets.length && buckets[i] > 0)
            .length
            .toDouble(),
    ];

    final usageDelta =
        _pctDelta(todayMetrics?.realUsage, yesterdayMetrics?.realUsage);
    final costDelta = _pctDelta(
      todayMetrics?.estimatedCostUsd,
      yesterdayMetrics?.estimatedCostUsd,
    );

    final agentGroups =
        todayData?.byAgent?.groups ?? const <UsageBreakdownGroup>[];
    final sortedAgentGroups = [...agentGroups]
      ..sort((a, b) => b.metrics.realUsage.compareTo(a.metrics.realUsage));
    final totalAgentUsage = sortedAgentGroups.fold<int>(
      0,
      (acc, g) => acc + g.metrics.realUsage,
    );
    final peakAgentUsage = sortedAgentGroups.isEmpty
        ? 1
        : (sortedAgentGroups.first.metrics.realUsage > 0
            ? sortedAgentGroups.first.metrics.realUsage
            : 1);

    final statTiles = InteractiveStatTiles<String>(
      tiles: [
        InteractiveStatTileData<String>(
          id: 'usage',
          label: '今日用量',
          value: todayMetrics == null
              ? '—'
              : formatTokens(todayMetrics.realUsage, empty: '0'),
          deltaText: usageDelta?.text,
          deltaTrend: usageDelta?.trend ?? 0,
          accent: c.primary,
          badge: todayMetrics?.cacheHitRate == null
              ? null
              : '命中 ${formatPercent(todayMetrics!.cacheHitRate)}',
          badgeColor: c.cacheRateColor(todayMetrics?.cacheHitRate),
          subtext: todayMetrics == null
              ? '统计载入中'
              : '入 ${formatTokens(todayMetrics.inputTokens, empty: '0')} · 出 ${formatTokens(todayMetrics.outputTotal, empty: '0')}',
          sparkline: tokenSpark,
          sparklineLabels: sparkLabels,
          sparklineFormatter: (v) => formatTokens(v.round(), empty: '0'),
          onTap: () => context.go('/usage'),
        ),
        InteractiveStatTileData<String>(
          id: 'cost',
          label: '今日费用',
          value: todayMetrics == null
              ? '—'
              : formatUsd(
                  todayMetrics.estimatedCostUsd,
                  priced: todayMetrics.priced,
                ),
          deltaText: costDelta?.text,
          deltaTrend: costDelta?.trend ?? 0,
          accent: usageTrendMetricColor(c, UsageTrendMetric.cost),
          subtext: todayMetrics == null
              ? '按今日小时曲线'
              : '${formatCompactInt(todayMetrics.eventCount)} 次调用',
          sparkline: costSpark,
          sparklineLabels: sparkLabels,
          sparklineFormatter: (v) => formatUsd(v, priced: true),
          onTap: () => context.go('/usage'),
        ),
        InteractiveStatTileData<String>(
          id: 'sessions',
          label: '当前活跃',
          value: '${activeSessions.length}',
          accent: confirmCount > 0
              ? c.confirm
              : (workingCount > 0 ? c.working : c.done),
          badge: confirmCount > 0
              ? '$confirmCount 待确认'
              : (workingCount > 0 ? '$workingCount 进行中' : null),
          badgeColor: confirmCount > 0 ? c.confirm : c.working,
          subtext: doneCount > 0 ? '已完成 $doneCount · 今日调用曲线' : '点击查看实时会话',
          sparkline: eventSpark,
          sparklineLabels: sparkLabels,
          sparklineFormatter: (v) => '${v.round()} 次',
          onTap: () => context.go('/sessions'),
        ),
        InteractiveStatTileData<String>(
          id: 'devices',
          label: conn.isLocalMode ? '本机状态' : '在线设备',
          value: conn.isLocalMode
              ? (onlineMachines > 0
                  ? '在线'
                  : (conn.isStarting ? '启动中' : '等待心跳'))
              : '$onlineMachines / ${machines.length}',
          accent: c.online,
          badge: !conn.isLocalMode && outdatedCount > 0
              ? '$outdatedCount 可更新'
              : null,
          badgeColor: c.working,
          subtext: conn.isLocalMode
              ? (machines.isNotEmpty
                  ? '${machines.first.machineName} · 点击查看本机详情'
                  : '本地单机模式')
              : (machines.isEmpty
                  ? '暂未接入设备'
                  : (onlineMachines == machines.length
                      ? '全部在线 · 近 12h 活跃数'
                      : '${machines.length - onlineMachines} 台离线')),
          sparkline: activeMachineSpark,
          sparklineLabels: machineSparkLabels,
          sparklineFormatter: (v) =>
              conn.isLocalMode ? '${v.round()} 活跃' : '${v.round()} 台活跃',
          onTap: () => context.go('/devices'),
        ),
      ],
    );

    Widget buildAgentShareList({int maxItems = 6}) {
      if (sortedAgentGroups.isEmpty || totalAgentUsage <= 0) {
        return const EmptyState(
          compact: true,
          icon: Icons.hub_outlined,
          title: '今日暂无用量',
        );
      }
      final shown = sortedAgentGroups.take(maxItems).toList();
      final ribbonSegments = <({Color color, int weight})>[
        for (final g in shown)
          if (g.metrics.realUsage > 0)
            (
              color: c.agentColor(g.key),
              weight: (g.metrics.realUsage * 1000 / totalAgentUsage)
                  .round()
                  .clamp(24, 1000),
            ),
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (ribbonSegments.length >= 2) ...[
            SizedBox(
              height: 6,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < ribbonSegments.length; i++) ...[
                    if (i > 0) const SizedBox(width: 2.5),
                    Expanded(
                      flex: ribbonSegments[i].weight,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: ribbonSegments[i].color.withValues(
                                alpha: c.isDark ? 0.88 : 0.84,
                              ),
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
            const QingyaDashedDivider(),
            const SizedBox(height: 8),
          ],
          for (var i = 0; i < shown.length; i++) ...[
            if (i > 0) const SizedBox(height: 6),
            Builder(
              builder: (_) {
                final g = shown[i];
                final color = c.agentColor(g.key);
                final ratio =
                    (g.metrics.realUsage / peakAgentUsage).clamp(0.04, 1.0);
                final share = g.metrics.realUsage / totalAgentUsage;
                return Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    hoverColor: c.surfaceSubtle.withValues(alpha: 0.72),
                    onTap: () => navigateToFilteredHistory(
                      context,
                      ref,
                      agent: g.key,
                      range: SessionHistoryRange.today,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              AgentIcon(agent: g.key, size: 15),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  agentDisplayName(g.key),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                              ),
                              Text(
                                formatTokens(
                                  g.metrics.realUsage,
                                  empty: '0',
                                ),
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                              SizedBox(
                                width: 40,
                                child: Text(
                                  '${(share * 100).toStringAsFixed(0)}%',
                                  textAlign: TextAlign.right,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: c.textTertiary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          LayoutBuilder(
                            builder: (context, constraints) {
                              final barW = (constraints.maxWidth * ratio)
                                  .clamp(8.0, constraints.maxWidth)
                                  .toDouble();
                              return Container(
                                height: 3.5,
                                decoration: BoxDecoration(
                                  color: c.surfaceSubtle,
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.pill),
                                ),
                                alignment: Alignment.centerLeft,
                                child: AnimatedContainer(
                                  duration: QingyaMotion.duration(
                                    context,
                                    QingyaMotion.progress,
                                  ),
                                  curve: QingyaMotion.enterCurve,
                                  width: barW,
                                  height: 3.5,
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      colors: [
                                        color.withValues(alpha: 0.72),
                                        color,
                                      ],
                                    ),
                                    borderRadius: BorderRadius.circular(
                                      QingyaRadius.pill,
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
        ],
      );
    }

    Widget agentDistributionCard({bool expandChild = false}) {
      final Widget content;
      if (isTodayLoading) {
        content = const QingyaChannelBarsSkeleton(itemCount: 4);
      } else if (sortedAgentGroups.isEmpty || totalAgentUsage <= 0) {
        content = const Center(
          child: EmptyState(
            compact: true,
            icon: Icons.hub_outlined,
            title: '今日暂无用量',
          ),
        );
      } else {
        content = expandChild
            ? Align(
                alignment: Alignment.topCenter,
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: buildAgentShareList(maxItems: ultraWide ? 12 : 8),
                ),
              )
            : buildAgentShareList(maxItems: 6);
      }

      return DashboardCard(
        title: '今日渠道',
        expandChild: expandChild,
        trailing: totalAgentUsage > 0
            ? Text(
                formatTokens(totalAgentUsage, empty: '0'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                  fontFeatures: kTabularFigures,
                ),
              )
            : null,
        child: content,
      );
    }

    Widget trendCard({double height = 240, bool expandHeight = false}) {
      if (isTodayLoading) {
        return DashboardCard(
          title: '今日趋势',
          expandChild: expandHeight,
          child: QingyaChartSkeleton(height: height),
        );
      }
      return UsageTrendChartCard(
        title: '今日趋势',
        points: trendPoints,
        height: height,
        expandHeight: expandHeight,
        allowControls: wide,
      );
    }

    Widget deviceActivityCard({bool expandChild = false}) =>
        DeviceActivityStripCard(
          machines: machines,
          sessions: activeSessions,
          todayByMachine: todayMachineMap,
          hourlyByMachine: machineHourly12,
          expandChild: expandChild,
          onTapMachine: (m) => _openDevice(context, m),
          onViewAll: () => context.go('/devices'),
        );

    Widget recentActivityCard({bool expandChild = false}) => RecentSessionsCard(
          liveSessions: activeSessions,
          historyItems: sessionHistory.items,
          maxItems: ultraWide ? 14 : (wide ? 8 : 6),
          expandChild: expandChild,
          onTapSession: (item) => _openRecentSession(context, item),
          onViewAll: () => context.go('/sessions'),
        );

    // 按区块拆平并用 ListView.builder 懒加载，每块自动获得独立 RepaintBoundary，避免整页一次性布局重绘。
    final sections = <Widget>[
      QingyaDisconnectBanner(
        connected: status.connected,
        error: status.error,
        connection: conn,
        onRetry: _refreshAll,
      ),
      if (isColdLoading)
        const KeyedSubtree(
          key: ValueKey('home-skeleton'),
          child: QingyaHomeSkeleton(),
        )
      else ...[
        // 条件提醒条：仅存在待确认会话时出现（轻芽精密仪表条样式，用 Stack 侧边条替代 IntrinsicHeight）
        if (confirmCount > 0) ...[
          QingyaTapScale(
            onTap: () => _openSession(context, confirmSessions.first),
            child: Container(
              decoration: BoxDecoration(
                color: Color.lerp(c.card, c.confirm, c.isDark ? 0.10 : 0.045),
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                border: Border.all(
                  color: c.confirm.withValues(alpha: c.isDark ? 0.36 : 0.24),
                ),
                boxShadow: c.cardShadow,
              ),
              clipBehavior: Clip.antiAlias,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  hoverColor: c.confirmSoft.withValues(alpha: 0.45),
                  onTap: () => _openSession(context, confirmSessions.first),
                  child: Stack(
                    children: [
                      Positioned(
                        left: 0,
                        top: 0,
                        bottom: 0,
                        width: 3,
                        child: ColoredBox(color: c.confirm),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 11, 13, 11),
                        child: Row(
                          children: [
                            QingyaBreathingDot(
                              color: c.confirm,
                              size: 7.5,
                              breathing: true,
                            ),
                            const SizedBox(width: 9),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: c.confirmSoft,
                                borderRadius: BorderRadius.circular(
                                  QingyaRadius.pill,
                                ),
                              ),
                              child: Text(
                                '$confirmCount 待确认',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: c.confirm,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                confirmSessions.first.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                            if (wide) ...[
                              const SizedBox(width: 10),
                              Text(
                                '立即处理',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: c.confirm,
                                ),
                              ),
                            ],
                            const SizedBox(width: 4),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 17,
                              color: c.confirm,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
        ],
        QingyaEntrance(index: 0, child: statTiles),
        SizedBox(height: wide ? 18 : 14),
        if (expanded) ...[
          QingyaEntrance(
            index: 1,
            child: SizedBox(
              height: heroRowHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: ultraWide ? 9 : 8,
                    child: RepaintBoundary(child: trendCard(expandHeight: true)),
                  ),
                  SizedBox(width: ultraWide ? 20 : 18),
                  Expanded(
                    flex: 4,
                    child: RepaintBoundary(
                      child: agentDistributionCard(expandChild: true),
                    ),
                  ),
                ],
              ),
            ),
          ),
          SizedBox(height: ultraWide ? 20 : 18),
          QingyaEntrance(
            index: 2,
            child: SizedBox(
              height: bottomRowHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: ultraWide ? 5 : 6,
                    child: RepaintBoundary(
                      child: deviceActivityCard(expandChild: true),
                    ),
                  ),
                  SizedBox(width: ultraWide ? 20 : 18),
                  Expanded(
                    flex: ultraWide ? 7 : 6,
                    child: RepaintBoundary(
                      child: recentActivityCard(expandChild: true),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ] else if (wide) ...[
          QingyaEntrance(
            index: 1,
            child: RepaintBoundary(child: trendCard(height: 224)),
          ),
          const SizedBox(height: 16),
          QingyaEntrance(
            index: 2,
            child: RepaintBoundary(child: agentDistributionCard()),
          ),
          const SizedBox(height: 16),
          QingyaEntrance(
            index: 3,
            child: RepaintBoundary(child: deviceActivityCard()),
          ),
          const SizedBox(height: 16),
          QingyaEntrance(
            index: 4,
            child: RepaintBoundary(child: recentActivityCard()),
          ),
        ] else ...[
          QingyaEntrance(
            index: 1,
            child: DashboardCard(
              title: _mobileChartTab == 0 ? '今日渠道' : '今日趋势',
              trailing: SegmentedToggle<int>(
                compact: true,
                value: _mobileChartTab,
                options: const [(0, '渠道'), (1, '趋势')],
                onChanged: (v) => setState(() => _mobileChartTab = v),
              ),
              child: AnimatedSize(
                duration: QingyaMotion.duration(context, QingyaMotion.standard),
                curve: QingyaMotion.enterCurve,
                alignment: Alignment.topCenter,
                child: QingyaSharedAxisSwitcher(
                  reverse: _mobileChartTab == 0,
                  child: _mobileChartTab == 0
                      ? KeyedSubtree(
                          key: const ValueKey('channels'),
                          child: SizedBox(
                            width: double.infinity,
                            child: isTodayLoading
                                ? const QingyaChannelBarsSkeleton(itemCount: 4)
                                : (sortedAgentGroups.isEmpty ||
                                        totalAgentUsage <= 0
                                    ? const Padding(
                                        padding:
                                            EdgeInsets.symmetric(vertical: 20),
                                        child: EmptyState(
                                          compact: true,
                                          icon: Icons.hub_outlined,
                                          title: '今日暂无用量',
                                        ),
                                      )
                                    : buildAgentShareList(maxItems: 5)),
                          ),
                        )
                      : KeyedSubtree(
                          key: const ValueKey('trend'),
                          child: SizedBox(
                            width: double.infinity,
                            height: 184,
                            child: isTodayLoading
                                ? const QingyaChartSkeleton(height: 184)
                                : Center(
                                    child: MiniTrendChart(
                                      labels: [
                                        for (final p in trendPoints) p.label,
                                      ],
                                      values: [
                                        for (final p in trendPoints)
                                          p.metrics.realUsage.toDouble(),
                                      ],
                                      valueFormatter: (v) =>
                                          formatTokens(v.round(), empty: '0'),
                                      height: 176,
                                    ),
                                  ),
                          ),
                        ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          QingyaEntrance(index: 2, child: deviceActivityCard()),
          const SizedBox(height: 14),
          QingyaEntrance(index: 3, child: recentActivityCard()),
        ],
      ],
    ];

    final listContent = ListView.builder(
      controller: _scrollCtrl,
      physics: qingyaScrollPhysics(alwaysScrollable: true),
      cacheExtent: kQingyaScrollCacheExtent,
      padding: EdgeInsets.fromLTRB(
        hPad,
        16,
        hPad,
        wide ? 32 : kFloatingDockClearance,
      ),
      itemCount: sections.length,
      itemBuilder: (context, index) => sections[index],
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
            onRefresh: _refreshAll,
            child: listContent,
          );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '总览',
            showMobileSettings: true,
            loading: wide && (status.loading || isTodayLoading),
            titleTrailing: !wide && sproutEnabled
                ? HomeSproutHeaderBadge(
                    growth: sproutGrowth,
                    streakDays: gardenSnap?.summary.currentStreak ?? 0,
                    onTap: () => unawaited(
                      showSproutGrowthSheet(
                        context,
                        growth: sproutGrowth,
                        doneCount: doneCount,
                        confirmCount: confirmCount,
                        garden: gardenSnap,
                        liveConsumer: (buildBody) => Consumer(
                          builder: (_, sheetRef, __) {
                            final st = sheetRef.watch(statusRepositoryProvider);
                            final td = sheetRef
                                .watch(todayOverviewUsageProvider)
                                .valueOrNull
                                ?.summary
                                .metrics;
                            final gd =
                                sheetRef.watch(sproutGardenProvider).valueOrNull;
                            final act = st.activeSessions;
                            final cCnt = act
                                .where((s) => s.state == SessionState.confirm)
                                .length;
                            final wCnt = act
                                .where((s) => s.state == SessionState.working)
                                .length;
                            final dCnt = act
                                .where((s) => s.state == SessionState.done)
                                .length;
                            final tok = td?.realUsage ??
                                st.sessions.fold<int>(
                                  0,
                                  (sum, s) => sum + (s.realUsage ?? 0),
                                );
                            final liveRaw = computeSproutWeightedScore(
                              metrics: td,
                              fallbackTotalTokens: tok,
                              fallbackEvents: td?.eventCount ?? 0,
                              sessionCount: dCnt,
                              hasActiveActivity: wCnt > 0 || cCnt > 0 || dCnt > 0,
                            );
                            final specScore = gd?.todaySpecimen?.score ?? 0;
                            final liveG = SproutGrowthState.compute(
                              connected: st.connected,
                              confirmCount: cCnt,
                              workingCount: wCnt,
                              doneCount: dCnt,
                              todayTokens: tok,
                              todayEvents: td?.eventCount ?? 0,
                              todayMetrics: td,
                              scoreOverride:
                                  specScore > liveRaw ? specScore : liveRaw,
                              variety: gd?.todaySpecimen?.variety,
                              equippedPot:
                                  gd?.profile.equippedPot ?? SproutPot.terracotta,
                            );
                            return buildBody(liveG, dCnt, cCnt, gd);
                          },
                        ),
                        onOpenSessions: () => context.go('/sessions'),
                        onOpenGarden: () => wide
                            ? context.go('/sprout')
                            : context.push('/mobile-sprout'),
                      ),
                    ),
                  )
                : null,
            actions: [
              if (!wide) const QuotaHeaderIconButton(),
              if (!wide)
                QingyaHeaderIconButton(
                  icon: Icons.search_rounded,
                  tooltip: '搜索',
                  onTap: () => unawaited(showQingyaCommandPalette(context, ref)),
                ),
              if (wide)
                QingyaAutoRefreshControl(
                  intervalProvider: overviewAutoRefreshProvider,
                  pendingProvider: overviewHasPendingUpdatesProvider,
                  loading: status.loading || isTodayLoading,
                  onSelectInterval: (interval) => ref
                      .read(todayOverviewUsageProvider.notifier)
                      .setAutoRefresh(interval),
                  onRefresh: _refreshAll,
                ),
            ],
          ),
          if (sproutEnabled && celebration != null)
            SproutCelebrationBanner(
              event: celebration,
              onDismiss: () =>
                  ref.read(sproutCelebrationProvider.notifier).state = null,
              onOpenGarden: () => wide
                  ? context.go('/sprout')
                  : context.push('/mobile-sprout'),
            ),
          Expanded(child: scrollBody),
        ],
      ),
    );
  }
}
