import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/session_history_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/activity_heatmap_card.dart';
import '../widgets/charts/cache_efficiency_gauge.dart';
import '../widgets/charts/donut_distribution_chart.dart';
import '../widgets/charts/ranked_breakdown_list.dart';
import '../widgets/charts/token_composition_bar.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/empty_state.dart';
import 'session_detail_page.dart';

/// 成本与效率分析中心（v3）：
/// 顶部吸顶全局筛选条（时间窗 / 设备 / 26 渠道）+ 4 KPI + 令牌构成条 +
/// 趋势与缓存表盘 + 五维分布排行与 24 周热力图（全面支持点击联动下钻历史会话）。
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
    final title = meta.title.trim().isNotEmpty ? meta.title.trim() : meta.sessionId;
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

  String _presetLabel(UsageRangePreset p) => switch (p) {
        UsageRangePreset.today => '今天',
        UsageRangePreset.day1 => '近24h',
        UsageRangePreset.day7 => '近7天',
        UsageRangePreset.day30 => '近30天',
        UsageRangePreset.all => '全部',
        UsageRangePreset.custom => '自定义',
      };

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

  List<DonutSlice> _buildBreakdownSlices(
    QingyaPalette c,
    List<UsageBreakdownGroup> groups,
    String groupBy,
  ) {
    if (groups.isEmpty) return const [];
    final palette = c.chartSeries;
    final top = groups.take(5).toList();
    final rest = groups.skip(5).toList();
    final slices = <DonutSlice>[];

    String shortLabel(UsageBreakdownGroup g) {
      final key = g.key;
      if (groupBy == 'agent') return agentDisplayName(key);
      if (groupBy == 'session') {
        final meta = g.sessionMeta;
        if (meta != null && meta.title.trim().isNotEmpty) {
          return meta.title.trim();
        }
        if (key.contains('\x1f')) {
          final parts = key.split('\x1f');
          if (parts.isNotEmpty && parts.last.trim().isNotEmpty) {
            return parts.last.trim();
          }
        }
        if (meta != null && meta.sessionId.trim().isNotEmpty) {
          return meta.sessionId.trim();
        }
      }
      if (groupBy == 'project' && key.contains('\x1f')) {
        final parts = key.split('\x1f');
        final path = parts.length > 1 ? parts[1] : key;
        final segs = path
            .replaceAll('\\', '/')
            .split('/')
            .where((e) => e.isNotEmpty)
            .toList();
        return segs.isEmpty ? path : segs.last;
      }
      return key.isEmpty ? 'unknown' : key;
    }

    for (var i = 0; i < top.length; i++) {
      final g = top[i];
      final Color sliceColor;
      if (groupBy == 'agent') {
        sliceColor = c.agentColor(g.key);
      } else if (groupBy == 'session' &&
          g.sessionMeta != null &&
          g.sessionMeta!.agent.isNotEmpty) {
        sliceColor = c.agentColor(g.sessionMeta!.agent);
      } else {
        sliceColor = palette[i % palette.length];
      }
      slices.add(
        DonutSlice(
          key: g.key,
          label: shortLabel(g),
          value: g.metrics.realUsage.toDouble(),
          color: sliceColor,
          formattedValue: formatTokens(g.metrics.realUsage, empty: '0'),
        ),
      );
    }
    if (rest.isNotEmpty) {
      final sum = rest.fold<int>(0, (acc, g) => acc + g.metrics.realUsage);
      if (sum > 0) {
        slices.add(
          DonutSlice(
            key: '__other__',
            label: '其他 (${rest.length})',
            value: sum.toDouble(),
            color: c.idle,
            formattedValue: formatTokens(sum, empty: '0'),
          ),
        );
      }
    }
    return slices;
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
    final slices = _buildBreakdownSlices(c, groups, q.groupBy);

    // 吸顶全局筛选头（滚看长图表时不丢失时间窗、设备与渠道上下文）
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
                padding: EdgeInsets.fromLTRB(
                  wide ? 22 : 14,
                  wide ? 12 : 10,
                  wide ? 22 : 14,
                  10,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    PageTopBar(
                      title: '用量分析',
                      subtitle: wide
                          ? '实报费用优先 · 5m/1h 缓存与长上下文阶梯价 · 图表支持下钻历史会话'
                          : null,
                      loading: snap.loading,
                      onRefresh: () => ref
                          .read(usageRepositoryProvider.notifier)
                          .refresh(forceNetwork: true),
                      trailing: snap.fromCache
                          ? Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: c.surfaceSubtle,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: c.border),
                              ),
                              child: Text(
                                '本地缓存',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textSecondary,
                                ),
                              ),
                            )
                          : null,
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        for (final preset in UsageRangePreset.values)
                          FilterPill(
                            label: _presetLabel(preset),
                            selected: q.preset == preset,
                            onTap: () {
                              if (preset == UsageRangePreset.custom) {
                                _pickCustom(q);
                              } else {
                                _apply(q.copyWith(preset: preset));
                              }
                            },
                          ),
                        const SizedBox(width: 4),
                        _UsagePopupFilter<String>(
                          icon: Icons.dns_outlined,
                          value: machineValue,
                          items: [
                            const ('', '全部设备'),
                            for (final mac in machines)
                              (mac.machineId, mac.machineName),
                          ],
                          onChanged: (v) {
                            if (v.isEmpty) {
                              _apply(q.copyWith(clearMachine: true));
                            } else {
                              _apply(q.copyWith(machineId: v));
                            }
                          },
                        ),
                        _UsagePopupFilter<String>(
                          icon: Icons.hub_outlined,
                          value: agentValue,
                          items: [
                            const ('', '全部渠道'),
                            for (final agent in agentOptions)
                              (agent, agentDisplayName(agent)),
                          ],
                          onChanged: (v) {
                            if (v.isEmpty) {
                              _apply(q.copyWith(clearAgent: true));
                            } else {
                              _apply(q.copyWith(agent: v));
                            }
                          },
                        ),
                      ],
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
          padding: EdgeInsets.all(48),
          child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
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

      final tokenSpark = [
        for (final p in trendPoints) p.metrics.realUsage.toDouble(),
      ];
      final costSpark = [
        for (final p in trendPoints) p.metrics.estimatedCostUsd ?? 0.0,
      ];
      final hitSpark = [
        for (final p in trendPoints) (p.metrics.cacheHitRate ?? 0.0) * 100.0,
      ];
      final eventSpark = [
        for (final p in trendPoints) p.metrics.eventCount.toDouble(),
      ];

      final kpis = <Widget>[
        KpiMetricCard(
          label: '真实用量',
          value: formatTokens(m.realUsage, empty: '0'),
          icon: Icons.toll_rounded,
          accent: c.primary,
          sparkline: tokenSpark,
          subtext: '${formatCompactInt(m.realUsage)} tokens',
        ),
        KpiMetricCard(
          label: '估算费用',
          value: formatUsd(m.estimatedCostUsd, priced: m.priced),
          icon: Icons.payments_outlined,
          accent: c.agentOpencode,
          sparkline: costSpark,
          subtext: m.priced ? '实报优先 + 公开价估算' : '含未定价模型',
        ),
        KpiMetricCard(
          label: '缓存命中率',
          value: formatPercent(m.cacheHitRate),
          icon: Icons.bolt_rounded,
          accent: c.done,
          progress: m.cacheHitRate,
          sparkline: hitSpark,
          subtext: '命中 ${formatTokens(m.cacheHitTokens, empty: '0')}',
        ),
        KpiMetricCard(
          label: '调用事件',
          value: formatCompactInt(m.eventCount),
          icon: Icons.layers_outlined,
          accent: c.agentPi,
          sparkline: eventSpark,
          sparklineAsBar: true,
          subtext:
              '入 ${formatTokens(m.inputTokens, empty: '0')} · 出 ${formatTokens(m.outputTotal, empty: '0')}',
        ),
      ];

      final trendCard = UsageTrendChartCard(
        title: q.trendByHour
            ? '用量趋势（按小时）'
            : (q.trendBucketed ? '用量趋势（分桶）' : '用量趋势（按天）'),
        subtitle: snap.fromCache ? '展示本地缓存 · 可点右上角刷新' : '已按本地时区对齐 · 支持堆叠流与缩放',
        points: trendPoints,
        height: expanded ? 256 : 220,
        expandHeight: expanded,
      );

      final cacheCard = CacheEfficiencyGaugeCard(
        metrics: m,
        expandHeight: expanded,
      );

      final heatmapCard = ActivityHeatmapCard(
        data: snap.heatmap,
        isDesktop: wide,
        onSelectDay: (day, _) => _drillDownDay(day, q),
      );

      final groupToggle = SegmentedToggle<String>(
        compact: true,
        value: q.groupBy,
        options: const [
          ('session', '会话'),
          ('model', '模型'),
          ('agent', '渠道'),
          ('project', '项目'),
          ('machine', '设备'),
        ],
        onChanged: (v) => _apply(q.copyWith(groupBy: v)),
      );

      final groupLabel = switch (q.groupBy) {
        'model' => '按模型',
        'machine' => '按设备',
        'agent' => '按渠道',
        'project' => '按项目',
        'session' => '按会话',
        _ => q.groupBy,
      };

      final donutDistributionCard = DashboardCard(
        title: '多维占比分布',
        subtitle: '点击或悬停分片查看占比',
        trailing: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
          decoration: BoxDecoration(
            color: c.primarySoft,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            groupLabel,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: c.primary,
            ),
          ),
        ),
        expandChild: true,
        child: Center(
          child: DonutDistributionChart(
            slices: slices,
            centerTitle: '总消耗',
            centerValue: formatTokens(m.realUsage, empty: '0'),
            size: 162,
          ),
        ),
      );

      final rankedListCard = DashboardCard(
        title: '消耗排行明细',
        subtitle: q.groupBy == 'session'
            ? '共 ${groups.length} 个主会话 · 展开后可直达会话详情'
            : '共 ${groups.length} 项 · 展开可查看细项并筛选关联历史会话',
        trailing: groupToggle,
        expandChild: true,
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: RankedBreakdownList(
            groups: groups,
            groupBy: q.groupBy,
            onOpenSession: (g) {
              if (g.sessionMeta != null) {
                _openSessionMeta(g.sessionMeta!);
              }
            },
            onDrillDown: (g) => _drillDownGroup(g, q, machines),
          ),
        ),
      );

      final breakdownCard = DashboardCard(
        title: '多维分布与排行',
        subtitle: q.groupBy == 'session'
            ? '共 ${groups.length} 个主会话 · 子代理已自动归并'
            : '共 ${groups.length} 项 · 展开可下钻关联历史会话',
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
            DonutDistributionChart(
              slices: slices,
              centerTitle: '总消耗',
              centerValue: formatTokens(m.realUsage, empty: '0'),
              size: wide ? 148 : 124,
            ),
            const SizedBox(height: 16),
            Divider(height: 1, color: c.divider),
            const SizedBox(height: 12),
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

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (expanded)
            SizedBox(
              height: 116,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < kpis.length; i++) ...[
                    if (i > 0) const SizedBox(width: 12),
                    Expanded(child: kpis[i]),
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
                      Expanded(child: kpis[0]),
                      const SizedBox(width: 10),
                      Expanded(child: kpis[1]),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  height: 110,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: kpis[2]),
                      const SizedBox(width: 10),
                      Expanded(child: kpis[3]),
                    ],
                  ),
                ),
              ],
            ),
          const SizedBox(height: 12),
          TokenCompositionCard(metrics: m),
          const SizedBox(height: 14),
          if (expanded) ...[
            SizedBox(
              height: 396,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(flex: 8, child: trendCard),
                  const SizedBox(width: 14),
                  Expanded(flex: 4, child: cacheCard),
                ],
              ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              height: 396,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(flex: 7, child: rankedListCard),
                  const SizedBox(width: 14),
                  Expanded(flex: 5, child: donutDistributionCard),
                ],
              ),
            ),
            const SizedBox(height: 14),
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
        wide ? 22 : 14,
        14,
        wide ? 22 : 14,
        28,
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
                      color: c.primary,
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
            height: 36,
            child: Row(
              children: [
                if (v == value)
                  Icon(Icons.check_rounded, size: 15, color: c.primary)
                else
                  const SizedBox(width: 15),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    text,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight:
                          v == value ? FontWeight.w700 : FontWeight.w500,
                      color: v == value ? c.primary : c.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: c.surfaceSubtle,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: c.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: c.textSecondary),
            const SizedBox(width: 5),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 112),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 3),
            Icon(Icons.expand_more_rounded, size: 15, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}
