import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 活跃日历热力图：桌面宽屏展示 24 周方格矩阵，移动端紧凑展示 16 周；
/// 支持悬停高亮边框、实时摘要条、月份/星期刻度与活跃/连续/峰值统计。
class ActivityHeatmapCard extends StatefulWidget {
  const ActivityHeatmapCard({
    super.key,
    required this.data,
    this.isDesktop = false,
    this.onSelectDay,
  });

  final UsageBreakdown? data;
  final bool isDesktop;
  final void Function(DateTime day, UsageMetrics metrics)? onSelectDay;

  @override
  State<ActivityHeatmapCard> createState() => _ActivityHeatmapCardState();
}

class _ActivityHeatmapCardState extends State<ActivityHeatmapCard> {
  String? _activeTip;
  String? _hoveredKey;

  String _localDayKey(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

  String _utcMidDayKey(DateTime day) {
    final mid = DateTime(day.year, day.month, day.day, 12).toUtc();
    return '${mid.year.toString().padLeft(4, '0')}-${mid.month.toString().padLeft(2, '0')}-${mid.day.toString().padLeft(2, '0')}';
  }

  List<Color> _scaleColors(QingyaPalette c) => [
        c.surfaceSubtle,
        Color.lerp(c.surfaceSubtle, c.primary, c.isDark ? 0.34 : 0.28)!,
        Color.lerp(c.surfaceSubtle, c.primary, c.isDark ? 0.58 : 0.52)!,
        Color.lerp(c.primary, c.primaryDark, 0.30)!,
        c.primaryDark,
      ];

  int _scaleCap(Iterable<int> values) {
    final positives = values.where((v) => v > 0).toList()..sort();
    if (positives.isEmpty) return 0;
    if (positives.length == 1) return positives.first;
    final idx =
        ((positives.length - 1) * 0.90).round().clamp(0, positives.length - 1);
    final p90 = positives[idx];
    return p90 <= 0 ? positives.last : p90;
  }

  Color _colorFor(QingyaPalette c, int value, int cap) {
    final levels = _scaleColors(c);
    if (value <= 0 || cap <= 0) return levels[0];
    final t = (value / cap).clamp(0.0, 1.0);
    final idx = (1 + (t * 3.999).floor()).clamp(1, 4);
    return levels[idx];
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final weeks = widget.isDesktop ? 24 : 16;
    final thisWeekMonday = today.subtract(Duration(days: today.weekday - 1));
    final gridStart =
        thisWeekMonday.subtract(Duration(days: (weeks - 1) * 7));

    final byKey = <String, UsageMetrics>{
      for (final g in widget.data?.groups ?? const <UsageBreakdownGroup>[])
        g.key: g.metrics,
    };

    UsageMetrics? metricsOf(DateTime day) =>
        byKey[_localDayKey(day)] ?? byKey[_utcMidDayKey(day)];

    final cells = <({DateTime day, UsageMetrics? metrics, bool future})>[];
    final positiveValues = <int>[];
    var activeDays = 0;
    var peakUsage = 0;

    for (var w = 0; w < weeks; w++) {
      for (var d = 0; d < 7; d++) {
        final day = gridStart.add(Duration(days: w * 7 + d));
        if (day.isAfter(today)) {
          cells.add((day: day, metrics: null, future: true));
          continue;
        }
        final m = metricsOf(day);
        final v = m?.realUsage ?? 0;
        if (v > 0) {
          positiveValues.add(v);
          activeDays++;
          if (v > peakUsage) peakUsage = v;
        }
        cells.add((day: day, metrics: m, future: false));
      }
    }

    // 计算当前连续活跃天数（从今天或昨天往回推）。
    var streak = 0;
    var cursor = today;
    if ((metricsOf(cursor)?.realUsage ?? 0) <= 0) {
      cursor = cursor.subtract(const Duration(days: 1));
    }
    while (!cursor.isBefore(gridStart)) {
      if ((metricsOf(cursor)?.realUsage ?? 0) > 0) {
        streak++;
        cursor = cursor.subtract(const Duration(days: 1));
      } else {
        break;
      }
    }

    final cap = _scaleCap(positiveValues);
    final scales = _scaleColors(c);

    // 顶部月份标签：每周周一所在月份发生变化时显示
    final monthLabels = <int, String>{};
    int? lastMonth;
    for (var w = 0; w < weeks; w++) {
      final monday = gridStart.add(Duration(days: w * 7));
      if (lastMonth == null || monday.month != lastMonth) {
        if (w == 0 ||
            w - (monthLabels.keys.isEmpty ? -2 : monthLabels.keys.last) >= 2) {
          monthLabels[w] = '${monday.month}月';
        }
        lastMonth = monday.month;
      }
    }

    String tipFor(DateTime day, UsageMetrics? m) {
      final label = _localDayKey(day);
      if (m == null || m.realUsage <= 0) return '$label · 无用量';
      final cost = m.estimatedCostUsd == null
          ? ''
          : ' · ${formatUsd(m.estimatedCostUsd, priced: m.priced)}';
      return '$label · ${formatTokens(m.realUsage)}$cost · ${m.eventCount} 次';
    }

    return DashboardCard(
      title: '活跃日历',
      subtitle: _activeTip ?? '近 $weeks 周每日消耗强度',
      trailing: Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          _StatChip(label: '活跃', value: '$activeDays 天'),
          _StatChip(
            label: '连续',
            value: '$streak 天',
            highlight: streak >= 3,
          ),
          if (widget.isDesktop && peakUsage > 0)
            _StatChip(
              label: '峰值日',
              value: formatTokens(peakUsage, empty: '0'),
            ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              const weekdayColWidth = 24.0;
              final gap = widget.isDesktop ? 4.0 : 3.0;
              final availWidth =
                  (constraints.maxWidth - weekdayColWidth).clamp(120.0, 1400.0);
              final cell = ((availWidth - gap * (weeks - 1)) / weeks)
                  .clamp(8.0, widget.isDesktop ? 22.0 : 18.0);
              final gridWidth = cell * weeks + gap * (weeks - 1);
              final gridHeight = cell * 7 + gap * 6;

              return Center(
                child: SizedBox(
                  width: weekdayColWidth + gridWidth,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // 顶部月份刻度行
                      Padding(
                        padding: const EdgeInsets.only(
                          left: weekdayColWidth,
                          bottom: 6,
                        ),
                        child: SizedBox(
                          height: 14,
                          width: gridWidth,
                          child: Row(
                            children: [
                              for (var w = 0; w < weeks; w++) ...[
                                if (w > 0) SizedBox(width: gap),
                                SizedBox(
                                  width: cell,
                                  child: OverflowBox(
                                    alignment: Alignment.centerLeft,
                                    maxWidth: 42,
                                    child: Text(
                                      monthLabels[w] ?? '',
                                      maxLines: 1,
                                      style: TextStyle(
                                        fontSize: 10,
                                        color: c.textTertiary,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                      // 主热力格 + 左侧星期刻度
                      SizedBox(
                        height: gridHeight,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(
                              width: weekdayColWidth,
                              child: Column(
                                children: [
                                  for (var d = 0; d < 7; d++) ...[
                                    if (d > 0) SizedBox(height: gap),
                                    SizedBox(
                                      height: cell,
                                      child: Align(
                                        alignment: Alignment.centerLeft,
                                        child: Text(
                                          d == 0
                                              ? '一'
                                              : (d == 2
                                                  ? '三'
                                                  : (d == 4 ? '五' : '')),
                                          style: TextStyle(
                                            fontSize: 10,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            SizedBox(
                              width: gridWidth,
                              child: Row(
                                children: [
                                  for (var w = 0; w < weeks; w++) ...[
                                    if (w > 0) SizedBox(width: gap),
                                    SizedBox(
                                      width: cell,
                                      child: Column(
                                        children: [
                                          for (var d = 0; d < 7; d++) ...[
                                            if (d > 0) SizedBox(height: gap),
                                            SizedBox(
                                              width: cell,
                                              height: cell,
                                              child: Builder(
                                                builder: (_) {
                                                  final item = cells[w * 7 + d];
                                                  if (item.future) {
                                                    return const SizedBox
                                                        .shrink();
                                                  }
                                                  final dayKey =
                                                      _localDayKey(item.day);
                                                  final val = item
                                                          .metrics?.realUsage ??
                                                      0;
                                                  final tip = tipFor(
                                                    item.day,
                                                    item.metrics,
                                                  );
                                                  final hovered =
                                                      _hoveredKey == dayKey;
                                                  final box = AnimatedContainer(
                                                    duration: const Duration(
                                                      milliseconds: 110,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: _colorFor(
                                                        c,
                                                        val,
                                                        cap,
                                                      ),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                        cell >= 14 ? 4 : 3,
                                                      ),
                                                      border: hovered
                                                          ? Border.all(
                                                              color:
                                                                  c.textPrimary,
                                                              width: 1.5,
                                                            )
                                                          : null,
                                                    ),
                                                  );
                                                  final canDrill = val > 0 &&
                                                      item.metrics != null &&
                                                      widget.onSelectDay !=
                                                          null;
                                                  if (widget.isDesktop) {
                                                    return MouseRegion(
                                                      cursor: canDrill
                                                          ? SystemMouseCursors
                                                              .click
                                                          : SystemMouseCursors
                                                              .basic,
                                                      onEnter: (_) =>
                                                          setState(() {
                                                        _hoveredKey = dayKey;
                                                        _activeTip = tip;
                                                      }),
                                                      onExit: (_) =>
                                                          setState(() {
                                                        if (_hoveredKey ==
                                                            dayKey) {
                                                          _hoveredKey = null;
                                                          _activeTip = null;
                                                        }
                                                      }),
                                                      child: GestureDetector(
                                                        onTap: canDrill
                                                            ? () => widget
                                                                    .onSelectDay!(
                                                                  item.day,
                                                                  item.metrics!,
                                                                )
                                                            : null,
                                                        child: Tooltip(
                                                          message: canDrill
                                                              ? '$tip（点击查看当日会话）'
                                                              : tip,
                                                          waitDuration:
                                                              const Duration(
                                                            milliseconds: 80,
                                                          ),
                                                          child: box,
                                                        ),
                                                      ),
                                                    );
                                                  }
                                                  return GestureDetector(
                                                    onTap: () {
                                                      if (_hoveredKey ==
                                                              dayKey &&
                                                          canDrill) {
                                                        widget.onSelectDay!(
                                                          item.day,
                                                          item.metrics!,
                                                        );
                                                        return;
                                                      }
                                                      setState(() {
                                                        _hoveredKey = dayKey;
                                                        _activeTip = canDrill
                                                            ? '$tip · 再点一次查看当日会话'
                                                            : tip;
                                                      });
                                                    },
                                                    child: box,
                                                  );
                                                },
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Text(
                widget.onSelectDay != null
                    ? (widget.isDesktop
                        ? '悬停预览 · 点击有数据日期直达当日历史会话'
                        : '点击日期查看详情，再点一次跳转当日会话')
                    : (widget.isDesktop ? '悬停方格查看当日用量与费用' : '点击方格查看当日详情'),
                style: TextStyle(fontSize: 11, color: c.textTertiary),
              ),
              const Spacer(),
              Text(
                '少',
                style: TextStyle(fontSize: 10.5, color: c.textTertiary),
              ),
              const SizedBox(width: 5),
              for (final color in scales) ...[
                Container(
                  width: 11,
                  height: 11,
                  margin: const EdgeInsets.symmetric(horizontal: 1.5),
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(2.5),
                  ),
                ),
              ],
              const SizedBox(width: 5),
              Text(
                '多',
                style: TextStyle(fontSize: 10.5, color: c.textTertiary),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StatChip extends StatelessWidget {
  const _StatChip({
    required this.label,
    required this.value,
    this.highlight = false,
  });

  final String label;
  final String value;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
      decoration: BoxDecoration(
        color: highlight ? c.primarySoft : c.surfaceSubtle,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              color: highlight ? c.primary : c.textTertiary,
            ),
          ),
          const SizedBox(width: 4),
          Text(
            value,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: highlight ? c.primary : c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
    );
  }
}
