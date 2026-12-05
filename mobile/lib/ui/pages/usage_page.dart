import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/session_history_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_events_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/activity_heatmap_card.dart';
import '../widgets/charts/cache_efficiency_gauge.dart';
import '../widgets/charts/ranked_breakdown_list.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/empty_state.dart';
import 'session_detail_page.dart';

/// 成本与效率分析中心（方案 A · Vercel / Stripe 极简观测台）：
/// - 单行吸顶精简工具条（标题 + 分段式时间切换 + 设备/渠道筛选 + 刷新）
/// - 4 格一体化细线大数字指标带（MetricStrip）
/// - 8:4 主视觉双栏：大趋势主图 + 缓存与令牌构成一体化面板（去除仪表盘与冗余令牌条卡）
/// - 全宽水平占比条形排行表（去除重复环图，支持五维切换与下钻历史会话）
/// - 24 周极简活跃日历
class UsagePage extends ConsumerStatefulWidget {
  const UsagePage({super.key});

  @override
  ConsumerState<UsagePage> createState() => _UsagePageState();
}

class _UsagePageState extends ConsumerState<UsagePage> {
  Future<void> _apply(UsageQueryState next) async {
    await ref.read(usageRepositoryProvider.notifier).setQuery(next);
  }

  void _openSessionMeta(UsageSessionMeta meta) {
    final title =
        meta.title.trim().isNotEmpty ? meta.title.trim() : meta.sessionId;
    if (isWideLayout(context)) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: title,
          child: SessionDetailPage(
            machineId: meta.machineId,
            agent: meta.agent,
            sessionId: meta.sessionId,
            embedded: true,
          ),
        ),
      );
    } else {
      context.push(
        '/sessions/${Uri.encodeComponent(meta.machineId)}/${Uri.encodeComponent(meta.agent)}/${Uri.encodeComponent(meta.sessionId)}',
      );
    }
  }

  void _drillDownGroup(
    UsageBreakdownGroup g,
    UsageQueryState q,
    List<Machine> machines,
  ) {
    final baseMachine = q.machineId ?? '';
    final baseAgent = q.agent ?? '';
    switch (q.groupBy) {
      case 'agent':
        navigateToFilteredHistory(
          context,
          ref,
          agent: g.key,
          machineId: baseMachine,
          sort: 'real_usage',
        );
      case 'machine':
        var targetId = g.key;
        for (final m in machines) {
          if (m.machineId == g.key || m.machineName == g.key) {
            targetId = m.machineId;
            break;
          }
        }
        navigateToFilteredHistory(
          context,
          ref,
          machineId: targetId,
          agent: baseAgent,
          sort: 'real_usage',
        );
      case 'model':
        navigateToFilteredHistory(
          context,
          ref,
          query: g.key,
          machineId: baseMachine,
          agent: baseAgent,
          sort: 'real_usage',
        );
      case 'project':
        var projTerm = g.key;
        if (projTerm.contains('\x1f')) {
          final parts = projTerm.split('\x1f');
          projTerm = parts.length > 1 ? parts[1] : parts.first;
        }
        final segs = projTerm
            .replaceAll('\\', '/')
            .split('/')
            .where((e) => e.isNotEmpty)
            .toList();
        navigateToFilteredHistory(
          context,
          ref,
          query: segs.isEmpty ? projTerm : segs.last,
          machineId: baseMachine,
          agent: baseAgent,
          sort: 'real_usage',
        );
      default:
        navigateToFilteredHistory(
          context,
          ref,
          query: g.key,
          machineId: baseMachine,
          agent: baseAgent,
        );
    }
  }

  void _drillDownDay(DateTime day, UsageQueryState q) {
    final start = DateTime(day.year, day.month, day.day);
    final end = DateTime(day.year, day.month, day.day, 23, 59, 59);
    final label =
        '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
    navigateToFilteredHistory(
      context,
      ref,
      machineId: q.machineId ?? '',
      agent: q.agent ?? '',
      customFrom: start,
      customTo: end,
      customDateLabel: label,
      sort: 'real_usage',
    );
  }

  Future<void> _pickCustom(UsageQueryState q) async {
    final now = DateTime.now();
    final from = await showDatePicker(
      context: context,
      initialDate: q.customFrom ?? now.subtract(const Duration(days: 7)),
      firstDate: DateTime(2024),
      lastDate: now,
      helpText: '选择开始日期',
    );
    if (from == null || !mounted) return;
    final to = await showDatePicker(
      context: context,
      initialDate: q.customTo ?? now,
      firstDate: from,
      lastDate: now,
      helpText: '选择结束日期',
    );
    if (to == null || !mounted) return;
    await _apply(
      q.copyWith(
        preset: UsageRangePreset.custom,
        customFrom: DateTime(from.year, from.month, from.day),
        customTo: DateTime(to.year, to.month, to.day, 23, 59, 59),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final viewport = viewportOf(context);
    final wide = viewport != QingyaViewport.compact;
    final expanded = viewport == QingyaViewport.expanded;

    final snap = ref.watch(usageRepositoryProvider);
    final machines = ref.watch(statusRepositoryProvider).machines;
    final q = snap.query;
    final m = snap.summary?.metrics;
    final machineIds = machines.map((e) => e.machineId).toSet();
    final machineValue =
        (q.machineId != null && machineIds.contains(q.machineId))
            ? q.machineId!
            : '';
    final agentOptions = buildUsageAgentOptions(snap.availableAgents, q.agent);
    final agentValue = (q.agent != null &&
            agentOptions.contains(q.agent!.trim().toLowerCase()))
        ? q.agent!.trim().toLowerCase()
        : '';

    final trendPoints = buildUsageTrendPoints(
      trend: snap.trend,
      agentTrend: snap.agentTrend,
      byHour: q.trendByHour,
      bucketed: q.trendBucketed,
      slots: q.trendSlots(),
    );
    final groups = snap.breakdown?.groups ?? const <UsageBreakdownGroup>[];

    final rangeToggle = SegmentedToggle<UsageRangePreset>(
      compact: true,
      value: q.preset,
      options: const [
        (UsageRangePreset.today, '今天'),
        (UsageRangePreset.day1, '24h'),
        (UsageRangePreset.day7, '7天'),
        (UsageRangePreset.day30, '30天'),
        (UsageRangePreset.all, '全部'),
      ],
      onChanged: (p) => _apply(q.copyWith(preset: p)),
    );

    final customBtn = Tooltip(
      message: '自定义日期范围',
      child: Material(
        color: q.preset == UsageRangePreset.custom ? c.textPrimary : c.card,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => _pickCustom(q),
          child: Container(
            height: 29,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: q.preset == UsageRangePreset.custom
                    ? c.textPrimary
                    : c.border,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.date_range_rounded,
                  size: 13.5,
                  color: q.preset == UsageRangePreset.custom
                      ? c.card
                      : c.textSecondary,
                ),
                if (q.preset == UsageRangePreset.custom) ...[
                  const SizedBox(width: 4),
                  Text(
                    '自定义',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: c.card,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );

    final machineFilter = _UsagePopupFilter<String>(
      icon: Icons.dns_outlined,
      value: machineValue,
      items: [
        const ('', '全部设备'),
        for (final mac in machines) (mac.machineId, mac.machineName),
      ],
      onChanged: (v) {
        if (v.isEmpty) {
          _apply(q.copyWith(clearMachine: true));
        } else {
          _apply(q.copyWith(machineId: v));
        }
      },
    );

    final agentFilter = _UsagePopupFilter<String>(
      icon: Icons.hub_outlined,
      value: agentValue,
      items: [
        const ('', '全部渠道'),
        for (final agent in agentOptions) (agent, agentDisplayName(agent)),
      ],
      onChanged: (v) {
        if (v.isEmpty) {
          _apply(q.copyWith(clearAgent: true));
        } else {
          _apply(q.copyWith(agent: v));
        }
      },
    );

    final refreshBtn = SizedBox(
      width: 30,
      height: 29,
      child: Material(
        color: c.card,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: snap.loading
              ? null
              : () => ref
                  .read(usageRepositoryProvider.notifier)
                  .refresh(forceNetwork: true),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: c.border),
            ),
            alignment: Alignment.center,
            child: snap.loading
                ? SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: c.textPrimary,
                    ),
                  )
                : Icon(
                    Icons.refresh_rounded,
                    size: 15,
                    color: c.textSecondary,
                  ),
          ),
        ),
      ),
    );

    // 单行超薄吸顶工具条（桌面端把标题与所有过滤收进一行，最大化留白给数据）
    Widget stickyHeader() => Container(
          decoration: BoxDecoration(
            color: c.card,
            border: Border(bottom: BorderSide(color: c.border)),
          ),
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1400),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: wide ? 24 : 14,
                  vertical: wide ? 10 : 9,
                ),
                child: expanded
                    ? Row(
                        children: [
                          Text(
                            '用量分析',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                              letterSpacing: -0.3,
                            ),
                          ),
                          if (snap.fromCache) ...[
                            const SizedBox(width: 8),
                            Text(
                              '缓存',
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                          const Spacer(),
                          rangeToggle,
                          const SizedBox(width: 6),
                          customBtn,
                          const SizedBox(width: 8),
                          machineFilter,
                          const SizedBox(width: 6),
                          agentFilter,
                          const SizedBox(width: 6),
                          refreshBtn,
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              if (!wide) ...[
                                const QingyaBrandMark(size: 22),
                                const SizedBox(width: 8),
                              ],
                              Text(
                                '用量分析',
                                style: TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w700,
                                  color: c.textPrimary,
                                  letterSpacing: -0.3,
                                ),
                              ),
                              const Spacer(),
                              refreshBtn,
                            ],
                          ),
                          const SizedBox(height: 8),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                rangeToggle,
                                const SizedBox(width: 6),
                                customBtn,
                                const SizedBox(width: 6),
                                machineFilter,
                                const SizedBox(width: 6),
                                agentFilter,
                              ],
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        );

    Widget buildBody() {
      if (snap.loading && m == null) {
        return const Padding(
          padding: EdgeInsets.all(64),
          child: Center(child: CircularProgressIndicator(strokeWidth: 1.8)),
        );
      }
      if (snap.error != null && m == null) {
        return DashboardCard(
          child: EmptyState(
            icon: Icons.error_outline_rounded,
            title: '用量加载失败',
            subtitle: snap.error!,
          ),
        );
      }
      if (m == null || m.eventCount == 0) {
        return const DashboardCard(
          child: EmptyState(
            icon: Icons.bar_chart_rounded,
            title: '这段时间还没有用量记录',
            subtitle: '切换时间跨度或确认监测端已开启用量上报',
          ),
        );
      }

      final metricStrip = MetricStrip(
        items: [
          MetricStripItem(
            label: '真实用量',
            value: formatTokens(m.realUsage, empty: '0'),
            accent: c.primary,
            subtext: '${formatCompactInt(m.realUsage)} tokens',
          ),
          MetricStripItem(
            label: '估算费用',
            value: formatUsd(m.estimatedCostUsd, priced: m.priced),
            accent: c.agentOpencode,
            badge: m.priced ? null : '部分未定价',
            subtext: m.priced ? '实报优先 + 公开价估算' : '其余按已定价模型汇总',
          ),
          MetricStripItem(
            label: '缓存命中率',
            value: formatPercent(m.cacheHitRate),
            accent: c.done,
            progress: m.cacheHitRate,
            subtext: '命中 ${formatTokens(m.cacheHitTokens, empty: '0')}',
          ),
          MetricStripItem(
            label: '调用事件',
            value: formatCompactInt(m.eventCount),
            accent: c.agentPi,
            badge: '查看明细 ›',
            subtext:
                '入 ${formatTokens(m.inputTokens, empty: '0')} · 出 ${formatTokens(m.outputTotal, empty: '0')}',
            onTap: () {
              final mappedRange = switch (q.preset) {
                UsageRangePreset.today => UsageEventsRange.today,
                UsageRangePreset.day1 => UsageEventsRange.day1,
                UsageRangePreset.day7 => UsageEventsRange.day7,
                UsageRangePreset.day30 => UsageEventsRange.day30,
                UsageRangePreset.all => UsageEventsRange.all,
                UsageRangePreset.custom => UsageEventsRange.custom,
              };
              navigateToRequestRecords(
                context,
                ref,
                range: mappedRange,
                customFrom: q.customFrom,
                customTo: q.customTo,
                machineId: q.machineId ?? '',
                agent: q.agent ?? '',
              );
            },
          ),
        ],
      );

      final trendCard = UsageTrendChartCard(
        title: q.trendByHour
            ? '消耗趋势 · 按小时'
            : (q.trendBucketed ? '消耗趋势 · 分桶' : '消耗趋势 · 按天'),
        subtitle: null,
        points: trendPoints,
        height: expanded ? 256 : 220,
        expandHeight: expanded,
      );

      final cacheCard = CacheEfficiencyGaugeCard(
        metrics: m,
        expandHeight: expanded,
      );

      final groupToggle = SegmentedToggle<String>(
        compact: true,
        value: q.groupBy,
        options: const [
          ('model', '模型'),
          ('agent', '渠道'),
          ('session', '会话'),
          ('project', '项目'),
          ('machine', '设备'),
        ],
        onChanged: (v) => _apply(q.copyWith(groupBy: v)),
      );

      final breakdownCard = DashboardCard(
        title: '分布排行',
        subtitle: q.groupBy == 'session'
            ? '共 ${groups.length} 个主会话 · 子代理已自动归并，点击行可展开或直达详情'
            : '共 ${groups.length} 项 · 点击行展开令牌构成，点右上箭头下钻历史会话',
        trailing: wide ? groupToggle : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!wide) ...[
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: groupToggle,
              ),
              const SizedBox(height: 12),
            ],
            RankedBreakdownList(
              groups: groups,
              groupBy: q.groupBy,
              onOpenSession: (g) {
                if (g.sessionMeta != null) {
                  _openSessionMeta(g.sessionMeta!);
                }
              },
              onDrillDown: (g) => _drillDownGroup(g, q, machines),
            ),
          ],
        ),
      );

      final heatmapCard = ActivityHeatmapCard(
        data: snap.heatmap,
        isDesktop: wide,
        onSelectDay: (day, _) => _drillDownDay(day, q),
      );

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          metricStrip,
          const SizedBox(height: 16),
          if (expanded) ...[
            SizedBox(
              height: 368,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(flex: 8, child: trendCard),
                  const SizedBox(width: 16),
                  Expanded(flex: 4, child: cacheCard),
                ],
              ),
            ),
            const SizedBox(height: 16),
            breakdownCard,
            const SizedBox(height: 16),
            heatmapCard,
          ] else ...[
            trendCard,
            const SizedBox(height: 12),
            cacheCard,
            const SizedBox(height: 12),
            breakdownCard,
            const SizedBox(height: 12),
            heatmapCard,
          ],
        ],
      );
    }

    final scrollBody = SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 14,
        16,
        wide ? 24 : 14,
        32,
      ),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1400),
          child: buildBody(),
        ),
      ),
    );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            stickyHeader(),
            Expanded(
              child: wide
                  ? scrollBody
                  : RefreshIndicator(
                      color: c.textPrimary,
                      onRefresh: () => ref
                          .read(usageRepositoryProvider.notifier)
                          .refresh(forceNetwork: true),
                      child: scrollBody,
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _UsagePopupFilter<T> extends StatelessWidget {
  const _UsagePopupFilter({
    required this.icon,
    required this.value,
    required this.items,
    required this.onChanged,
  });

  final IconData icon;
  final T value;
  final List<(T, String)> items;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    var label = '';
    for (final (v, text) in items) {
      if (v == value) {
        label = text;
        break;
      }
    }
    return PopupMenuButton<T>(
      initialValue: value,
      onSelected: onChanged,
      itemBuilder: (_) => [
        for (final (v, text) in items)
          PopupMenuItem<T>(
            value: v,
            height: 34,
            child: Row(
              children: [
                if (v == value)
                  Icon(Icons.check_rounded, size: 14, color: c.textPrimary)
                else
                  const SizedBox(width: 14),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    text,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight:
                          v == value ? FontWeight.w600 : FontWeight.w400,
                      color: c.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
      child: Container(
        height: 29,
        padding: const EdgeInsets.symmetric(horizontal: 9),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: c.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13.5, color: c.textTertiary),
            const SizedBox(width: 5),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 108),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: c.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 2),
            Icon(Icons.expand_more_rounded, size: 14, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}
