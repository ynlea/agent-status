import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 活跃日历热力图（借鉴 oh-my-cpa TokenHeatmap）：
/// - 三态分层 + 平方根连续色阶：未采集 / 已采集为 0 / 有量日（避免单日极值压扁其余日期）
/// - 完整周一至周日 7 行标注，桌面 24 周 / 手机 12 周大格点选摘要
class ActivityHeatmapCard extends StatefulWidget {
  const ActivityHeatmapCard({
    super.key,
    required this.data,
    this.isDesktop = false,
    this.expandHeight = false,
    this.onSelectDay,
  });

  final UsageBreakdown? data;
  final bool isDesktop;
  final bool expandHeight;
  final void Function(DateTime day, UsageMetrics metrics)? onSelectDay;

  @override
  State<ActivityHeatmapCard> createState() => _ActivityHeatmapCardState();
}

class _ActivityHeatmapCardState extends State<ActivityHeatmapCard> {
  static const _weekdayLabels = ['一', '二', '三', '四', '五', '六', '日'];
  String? _hoveredKey;
  DateTime? _selectedDay;
  UsageMetrics? _selectedMetrics;

  String _localDayKey(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

  String _utcMidDayKey(DateTime day) {
    final mid = DateTime(day.year, day.month, day.day, 12).toUtc();
    return '${mid.year.toString().padLeft(4, '0')}-${mid.month.toString().padLeft(2, '0')}-${mid.day.toString().padLeft(2, '0')}';
  }

  List<Color> _legendSwatches(QingyaPalette c) => [
        c.heatmapUnrecorded,
        c.heatmapValueColor(0.20),
        c.heatmapValueColor(0.48),
        c.heatmapValueColor(0.75),
        c.heatmapValueColor(1.0),
      ];

  int _scaleCap(Iterable<int> values) {
    final positives = values.where((v) => v > 0).toList()..sort();
    if (positives.isEmpty) return 0;
    if (positives.length == 1) return positives.first;
    final idx =
        ((positives.length - 1) * 0.92).round().clamp(0, positives.length - 1);
    final p92 = positives[idx];
    return p92 <= 0 ? positives.last : p92;
  }

  Color _colorFor(QingyaPalette c, UsageMetrics? metrics, int cap) {
    if (metrics == null) return c.heatmapUnrecorded;
    final value = metrics.realUsage;
    if (value <= 0 || cap <= 0) return c.heatmapZero;
    final sqrtNorm = math.sqrt((value / cap).clamp(0.0, 1.0));
    return c.heatmapValueColor(sqrtNorm);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final weeks = widget.isDesktop ? 24 : 12;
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
        }
        cells.add((day: day, metrics: m, future: false));
      }
    }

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
    final scales = _legendSwatches(c);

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
      return '$label · ${formatTokens(m.realUsage)}$cost';
    }

    return DashboardCard(
      title: '活跃日历',
      expandChild: widget.expandHeight,
      trailing: Text(
        '活跃 $activeDays 天 · 连续 $streak 天',
        style: TextStyle(
          fontSize: 12,
          color: c.textTertiary,
          fontFeatures: kTabularFigures,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisAlignment: widget.expandHeight
            ? MainAxisAlignment.spaceBetween
            : MainAxisAlignment.start,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              const weekdayColWidth = 22.0;
              final gap = widget.isDesktop ? 4.5 : 5.0;
              final availWidth =
                  (constraints.maxWidth - weekdayColWidth).clamp(120.0, 1400.0);
              final cell = ((availWidth - gap * (weeks - 1)) / weeks)
                  .clamp(10.0, widget.isDesktop ? 22.0 : 26.0);
              final gridWidth = cell * weeks + gap * (weeks - 1);
              final gridHeight = cell * 7 + gap * 6;

              return Center(
                child: SizedBox(
                  width: weekdayColWidth + gridWidth,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(
                          left: weekdayColWidth,
                          bottom: 7,
                        ),
                        child: SizedBox(
                          height: 15,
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
                                        fontSize: 10.5,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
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
                                          _weekdayLabels[d],
                                          style: TextStyle(
                                            fontSize: 10.5,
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
                                                  final activeCell =
                                                      _hoveredKey == dayKey ||
                                                          (_selectedDay !=
                                                                  null &&
                                                              _localDayKey(
                                                                    _selectedDay!,
                                                                  ) ==
                                                                  dayKey);
                                                  final box = AnimatedContainer(
                                                    duration: const Duration(
                                                      milliseconds: 120,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: _colorFor(
                                                        c,
                                                        item.metrics,
                                                        cap,
                                                      ),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                        3,
                                                      ),
                                                      border: activeCell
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
                                                      }),
                                                      onExit: (_) =>
                                                          setState(() {
                                                        if (_hoveredKey ==
                                                            dayKey) {
                                                          _hoveredKey = null;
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
                                                          message: tip,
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
                                                      final sameSelected =
                                                          _selectedDay != null &&
                                                              _localDayKey(
                                                                    _selectedDay!,
                                                                  ) ==
                                                                  dayKey;
                                                      if (sameSelected &&
                                                          canDrill) {
                                                        widget.onSelectDay!(
                                                          item.day,
                                                          item.metrics!,
                                                        );
                                                        return;
                                                      }
                                                      setState(() {
                                                        _selectedDay = item.day;
                                                        _selectedMetrics =
                                                            item.metrics;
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
          // 手机端轻点日期后直接展开清晰摘要条 + 一键查看会话
          if (!widget.isDesktop && _selectedDay != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      tipFor(_selectedDay!, _selectedMetrics),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                  if ((_selectedMetrics?.realUsage ?? 0) > 0 &&
                      _selectedMetrics != null &&
                      widget.onSelectDay != null) ...[
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () => widget.onSelectDay!(
                        _selectedDay!,
                        _selectedMetrics!,
                      ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text('查看日报 ›'),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Text(
                '少',
                style: TextStyle(fontSize: 11, color: c.textTertiary),
              ),
              const SizedBox(width: 6),
              for (final color in scales)
                Container(
                  width: 11,
                  height: 11,
                  margin: const EdgeInsets.symmetric(horizontal: 2),
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              const SizedBox(width: 6),
              Text(
                '多',
                style: TextStyle(fontSize: 11, color: c.textTertiary),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
