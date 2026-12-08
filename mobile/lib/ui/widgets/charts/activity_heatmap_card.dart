import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../data/repo/live_refresh_coordinator.dart';
import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 活跃日历热力图：
/// - 整块 CustomPaint 一次性绘制 24×7 / 12×7 网格，单 MouseRegion 坐标反算悬停与点击
/// - 滚动期间跳过悬停更新，消除大量独立组件带来的命中检测与重绘卡顿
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

class _HeatmapCell {
  const _HeatmapCell({
    required this.day,
    required this.dayKey,
    required this.metrics,
    required this.future,
  });

  final DateTime day;
  final String dayKey;
  final UsageMetrics? metrics;
  final bool future;
}

class _ActivityHeatmapCardState extends State<ActivityHeatmapCard> {
  static const _weekdayLabels = ['一', '二', '三', '四', '五', '六', '日'];

  final ValueNotifier<int?> _hoveredIdx = ValueNotifier<int?>(null);
  int? _selectedIdx;

  // 缓存当前时间窗计算结果，避免悬停/局部刷新时反复重排与排序。
  int _cachedWeeks = 0;
  String _cachedTodayKey = '';
  UsageBreakdown? _cachedData;
  List<_HeatmapCell> _cells = const [];
  int _activeDays = 0;
  int _streak = 0;
  int _cap = 0;
  Map<int, String> _monthLabels = const {};

  @override
  void initState() {
    super.initState();
    _ensurePrepared();
  }

  @override
  void didUpdateWidget(covariant ActivityHeatmapCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.data, widget.data) ||
        oldWidget.isDesktop != widget.isDesktop) {
      _ensurePrepared(force: true);
    }
  }

  @override
  void dispose() {
    _hoveredIdx.dispose();
    super.dispose();
  }

  String _localDayKey(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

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

  void _ensurePrepared({bool force = false}) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final todayKey = _localDayKey(today);
    final weeks = widget.isDesktop ? 24 : 12;
    if (!force &&
        _cachedWeeks == weeks &&
        _cachedTodayKey == todayKey &&
        identical(_cachedData, widget.data)) {
      return;
    }

    _cachedWeeks = weeks;
    _cachedTodayKey = todayKey;
    _cachedData = widget.data;

    final thisWeekMonday = today.subtract(Duration(days: today.weekday - 1));
    final gridStart =
        thisWeekMonday.subtract(Duration(days: (weeks - 1) * 7));

    final byKey = <String, UsageMetrics>{
      for (final g in widget.data?.groups ?? const <UsageBreakdownGroup>[])
        g.key: g.metrics,
    };

    UsageMetrics? metricsOf(DateTime day) => byKey[_localDayKey(day)];

    final cells = <_HeatmapCell>[];
    final positiveValues = <int>[];
    var activeDays = 0;

    for (var w = 0; w < weeks; w++) {
      for (var d = 0; d < 7; d++) {
        final day = gridStart.add(Duration(days: w * 7 + d));
        final dayKey = _localDayKey(day);
        if (day.isAfter(today)) {
          cells.add(
            _HeatmapCell(day: day, dayKey: dayKey, metrics: null, future: true),
          );
          continue;
        }
        final m = byKey[dayKey];
        final v = m?.realUsage ?? 0;
        if (v > 0) {
          positiveValues.add(v);
          activeDays++;
        }
        cells.add(
          _HeatmapCell(day: day, dayKey: dayKey, metrics: m, future: false),
        );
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

    _cells = cells;
    _activeDays = activeDays;
    _streak = streak;
    _cap = _scaleCap(positiveValues);
    _monthLabels = monthLabels;

    if (_selectedIdx != null && _selectedIdx! >= _cells.length) {
      _selectedIdx = null;
    }
    if (_hoveredIdx.value != null && _hoveredIdx.value! >= _cells.length) {
      _hoveredIdx.value = null;
    }
  }

  String _tipFor(_HeatmapCell cell) {
    final m = cell.metrics;
    if (m == null || m.realUsage <= 0) return '${cell.dayKey} · 无用量';
    final cost = m.estimatedCostUsd == null
        ? ''
        : ' · ${formatUsd(m.estimatedCostUsd, priced: m.priced)}';
    return '${cell.dayKey} · ${formatTokens(m.realUsage)}$cost';
  }

  int? _hitTestCell(
    Offset localPosition, {
    required int weeks,
    required double cell,
    required double gap,
  }) {
    final step = cell + gap;
    if (step <= 0) return null;
    final dx = localPosition.dx;
    final dy = localPosition.dy;
    if (dx < 0 || dy < 0) return null;
    final w = (dx / step).floor();
    final d = (dy / step).floor();
    if (w < 0 || w >= weeks || d < 0 || d >= 7) return null;
    // 落在格子间隙时不误选相邻日期。
    if (dx - w * step > cell || dy - d * step > cell) return null;
    final idx = w * 7 + d;
    if (idx < 0 || idx >= _cells.length || _cells[idx].future) return null;
    return idx;
  }

  void _handleTap(
    Offset localPosition, {
    required int weeks,
    required double cell,
    required double gap,
  }) {
    final idx = _hitTestCell(localPosition, weeks: weeks, cell: cell, gap: gap);
    if (idx == null) return;
    final item = _cells[idx];
    final canDrill = (item.metrics?.realUsage ?? 0) > 0 &&
        item.metrics != null &&
        widget.onSelectDay != null;
    if (widget.isDesktop) {
      if (canDrill) {
        widget.onSelectDay!(item.day, item.metrics!);
      }
      return;
    }
    if (_selectedIdx == idx && canDrill) {
      widget.onSelectDay!(item.day, item.metrics!);
      return;
    }
    setState(() => _selectedIdx = idx);
  }

  @override
  Widget build(BuildContext context) {
    _ensurePrepared();
    final c = context.qingya;
    final weeks = _cachedWeeks;
    final scales = _legendSwatches(c);
    final colors = <Color?>[
      for (final item in _cells)
        item.future ? null : _colorFor(c, item.metrics, _cap),
    ];
    final selectedCell =
        (_selectedIdx != null && _selectedIdx! < _cells.length)
            ? _cells[_selectedIdx!]
            : null;

    return DashboardCard(
      title: '活跃日历',
      expandChild: widget.expandHeight,
      trailing: Text(
        '活跃 $_activeDays 天 · 连续 $_streak 天',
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

              final gridCanvas = GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (details) => _handleTap(
                  details.localPosition,
                  weeks: weeks,
                  cell: cell,
                  gap: gap,
                ),
                child: RepaintBoundary(
                  child: CustomPaint(
                    size: Size(gridWidth, gridHeight),
                    painter: _HeatmapGridPainter(
                      weeks: weeks,
                      cell: cell,
                      gap: gap,
                      colors: colors,
                      selectedIdx: _selectedIdx,
                      hoveredIdx: _hoveredIdx,
                      highlightBorderColor: c.textPrimary,
                    ),
                  ),
                ),
              );

              final interactiveGrid = widget.isDesktop
                  ? MouseRegion(
                      cursor: widget.onSelectDay != null
                          ? SystemMouseCursors.click
                          : SystemMouseCursors.basic,
                      onHover: (event) {
                        // 滚动或切页期间跳过悬停反算，保证滚轮 100% 流畅跟手。
                        if (UiInteractionGate.instance.isBusy) return;
                        final idx = _hitTestCell(
                          event.localPosition,
                          weeks: weeks,
                          cell: cell,
                          gap: gap,
                        );
                        if (_hoveredIdx.value != idx) {
                          _hoveredIdx.value = idx;
                        }
                      },
                      onExit: (_) {
                        if (_hoveredIdx.value != null) {
                          _hoveredIdx.value = null;
                        }
                      },
                      child: gridCanvas,
                    )
                  : gridCanvas;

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
                                      _monthLabels[w] ?? '',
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
                              height: gridHeight,
                              child: interactiveGrid,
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
          // 手机端轻点日期后直接展开清晰摘要条 + 一键查看日报
          if (!widget.isDesktop && selectedCell != null) ...[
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
                      _tipFor(selectedCell),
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
                  if ((selectedCell.metrics?.realUsage ?? 0) > 0 &&
                      selectedCell.metrics != null &&
                      widget.onSelectDay != null) ...[
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () => widget.onSelectDay!(
                        selectedCell.day,
                        selectedCell.metrics!,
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
            children: [
              if (widget.isDesktop)
                Expanded(
                  child: ValueListenableBuilder<int?>(
                    valueListenable: _hoveredIdx,
                    builder: (_, idx, __) {
                      final hovered = (idx != null && idx < _cells.length)
                          ? _cells[idx]
                          : null;
                      return Text(
                        hovered != null
                            ? _tipFor(hovered)
                            : '悬停查看单日用量 · 点击下钻',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: hovered != null
                              ? c.textPrimary
                              : c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      );
                    },
                  ),
                )
              else
                const Spacer(),
              const SizedBox(width: 8),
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

class _HeatmapGridPainter extends CustomPainter {
  _HeatmapGridPainter({
    required this.weeks,
    required this.cell,
    required this.gap,
    required this.colors,
    required this.selectedIdx,
    required this.hoveredIdx,
    required this.highlightBorderColor,
  }) : super(repaint: hoveredIdx);

  final int weeks;
  final double cell;
  final double gap;
  final List<Color?> colors;
  final int? selectedIdx;
  final ValueNotifier<int?> hoveredIdx;
  final Color highlightBorderColor;

  @override
  void paint(Canvas canvas, Size size) {
    final step = cell + gap;
    final fillPaint = Paint()..style = PaintingStyle.fill;
    final activeIdx = hoveredIdx.value ?? selectedIdx;
    const radius = Radius.circular(3);

    for (var w = 0; w < weeks; w++) {
      final left = w * step;
      for (var d = 0; d < 7; d++) {
        final idx = w * 7 + d;
        if (idx >= colors.length) continue;
        final color = colors[idx];
        if (color == null) continue;
        final top = d * step;
        final rect = Rect.fromLTWH(left, top, cell, cell);
        final rrect = RRect.fromRectAndRadius(rect, radius);
        fillPaint.color = color;
        canvas.drawRRect(rrect, fillPaint);

        if (idx == activeIdx) {
          final borderPaint = Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5
            ..color = highlightBorderColor;
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect.deflate(0.75), radius),
            borderPaint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _HeatmapGridPainter oldDelegate) {
    if (oldDelegate.weeks != weeks ||
        oldDelegate.cell != cell ||
        oldDelegate.gap != gap ||
        oldDelegate.selectedIdx != selectedIdx ||
        oldDelegate.highlightBorderColor != highlightBorderColor ||
        oldDelegate.colors.length != colors.length) {
      return true;
    }
    for (var i = 0; i < colors.length; i++) {
      if (oldDelegate.colors[i] != colors[i]) return true;
    }
    return false;
  }
}
