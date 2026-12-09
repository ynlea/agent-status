import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../data/repo/live_refresh_coordinator.dart';
import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 轻芽活跃日历（五阶嫩芽生长阵）：
/// - 将单日强度映射为 5 种差异鲜明的轻芽剪影：休眠种微点 / 破土立芽 / 单叶嫩芽 / 双叶对生 / 双叶金花初绽
/// - 整块 CustomPaint 一次性绘制 24×7 / 12×7 阵面与连续活跃底衬，零单格组件膨胀
/// - 支持图例五阶联动高亮、桌面悬停即时读数与点击下钻单日详情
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
    required this.stage,
    required this.inStreak,
  });

  final DateTime day;
  final String dayKey;
  final UsageMetrics? metrics;
  final bool future;
  final int stage; // 0..4
  final bool inStreak;
}

class _ActivityHeatmapCardState extends State<ActivityHeatmapCard> {
  static const _weekdayLabels = ['一', '二', '三', '四', '五', '六', '日'];
  static const _stageNames = ['休眠种', '破土芽', '初生嫩芽', '抽枝展叶', '繁芽初绽'];
  static const _stageHints = [
    '无用量记录',
    '轻度活跃',
    '稳定推进',
    '主力高产',
    '峰值高光',
  ];

  final ValueNotifier<int?> _hoveredIdx = ValueNotifier<int?>(null);
  final ValueNotifier<int?> _hoveredLegendStage = ValueNotifier<int?>(null);
  late final Listenable _repaintNotifier =
      Listenable.merge([_hoveredIdx, _hoveredLegendStage]);

  int? _selectedIdx;
  int? _pinnedStage;

  // 缓存当前时间窗计算结果，避免悬停/局部刷新时反复重排与排序。
  int _cachedWeeks = 0;
  String _cachedTodayKey = '';
  UsageBreakdown? _cachedData;
  List<_HeatmapCell> _cells = const [];
  List<int> _stageCounts = const [0, 0, 0, 0, 0];
  int _activeDays = 0;
  int _streak = 0;
  Map<int, String> _monthLabels = const {};
  Set<int> _monthSeparators = const {};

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
    _hoveredLegendStage.dispose();
    super.dispose();
  }

  String _localDayKey(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

  int _scaleCap(Iterable<int> values) {
    final positives = values.where((v) => v > 0).toList()..sort();
    if (positives.isEmpty) return 0;
    if (positives.length == 1) return positives.first;
    final idx =
        ((positives.length - 1) * 0.92).round().clamp(0, positives.length - 1);
    final p92 = positives[idx];
    return p92 <= 0 ? positives.last : p92;
  }

  int _stageFor(UsageMetrics? metrics, int cap) {
    final value = metrics?.realUsage ?? 0;
    if (value <= 0 || cap <= 0) return 0;
    final norm = math.sqrt((value / cap).clamp(0.0, 1.0));
    if (norm < 0.36) return 1;
    if (norm < 0.60) return 2;
    if (norm < 0.84) return 3;
    return 4;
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

    // 先算连续天数与参与当前连击的日期集合，再构建五阶形态网格。
    final streakKeys = <String>{};
    var cursor = today;
    if ((metricsOf(cursor)?.realUsage ?? 0) <= 0) {
      cursor = cursor.subtract(const Duration(days: 1));
    }
    while (!cursor.isBefore(gridStart)) {
      if ((metricsOf(cursor)?.realUsage ?? 0) > 0) {
        streakKeys.add(_localDayKey(cursor));
        cursor = cursor.subtract(const Duration(days: 1));
      } else {
        break;
      }
    }

    final positiveValues = <int>[];
    var activeDays = 0;
    for (var w = 0; w < weeks; w++) {
      for (var d = 0; d < 7; d++) {
        final day = gridStart.add(Duration(days: w * 7 + d));
        if (day.isAfter(today)) continue;
        final v = byKey[_localDayKey(day)]?.realUsage ?? 0;
        if (v > 0) {
          positiveValues.add(v);
          activeDays++;
        }
      }
    }

    final cap = _scaleCap(positiveValues);
    final cells = <_HeatmapCell>[];
    final stageCounts = List<int>.filled(5, 0);

    for (var w = 0; w < weeks; w++) {
      for (var d = 0; d < 7; d++) {
        final day = gridStart.add(Duration(days: w * 7 + d));
        final dayKey = _localDayKey(day);
        if (day.isAfter(today)) {
          cells.add(
            _HeatmapCell(
              day: day,
              dayKey: dayKey,
              metrics: null,
              future: true,
              stage: 0,
              inStreak: false,
            ),
          );
          continue;
        }
        final m = byKey[dayKey];
        final stage = _stageFor(m, cap);
        stageCounts[stage]++;
        cells.add(
          _HeatmapCell(
            day: day,
            dayKey: dayKey,
            metrics: m,
            future: false,
            stage: stage,
            inStreak: streakKeys.contains(dayKey),
          ),
        );
      }
    }

    final monthLabels = <int, String>{};
    final monthSeparators = <int>{};
    int? lastMonth;
    for (var w = 0; w < weeks; w++) {
      final monday = gridStart.add(Duration(days: w * 7));
      if (lastMonth == null || monday.month != lastMonth) {
        if (w == 0 ||
            w - (monthLabels.keys.isEmpty ? -2 : monthLabels.keys.last) >= 2) {
          monthLabels[w] = '${monday.month}月';
        }
        if (lastMonth != null) {
          monthSeparators.add(w);
        }
        lastMonth = monday.month;
      }
    }

    _cells = cells;
    _stageCounts = stageCounts;
    _activeDays = activeDays;
    _streak = streakKeys.length;
    _monthLabels = monthLabels;
    _monthSeparators = monthSeparators;

    if (_selectedIdx != null && _selectedIdx! >= _cells.length) {
      _selectedIdx = null;
    }
    if (_hoveredIdx.value != null && _hoveredIdx.value! >= _cells.length) {
      _hoveredIdx.value = null;
    }
  }

  String _tipFor(_HeatmapCell cell) {
    final stageName = _stageNames[cell.stage];
    final m = cell.metrics;
    if (m == null || m.realUsage <= 0) {
      return '${cell.dayKey} · $stageName · 无用量';
    }
    final cost = m.estimatedCostUsd == null
        ? ''
        : ' · ${formatUsd(m.estimatedCostUsd, priced: m.priced)}';
    return '${cell.dayKey} · $stageName · ${formatTokens(m.realUsage)}$cost';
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

  int? _hitTestLegendStage(double dx, {required double slotSize}) {
    if (dx < 0 || slotSize <= 0) return null;
    final idx = (dx / slotSize).floor();
    if (idx < 0 || idx > 4) return null;
    return idx;
  }

  Widget _buildTrailing(QingyaPalette c) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '活跃 $_activeDays 天',
          style: TextStyle(
            fontSize: 12,
            color: c.textTertiary,
            fontFeatures: kTabularFigures,
          ),
        ),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(
            color: _streak > 0 ? c.sproutStreakBg : c.surfaceSubtle,
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
          ),
          child: Text(
            '连续 $_streak 天',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: _streak > 0 ? c.sproutStreakFg : c.textTertiary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildLegend(QingyaPalette c) {
    const slotW = 18.0;
    const legendH = 18.0;
    const totalW = slotW * 5;

    final legendPaint = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) {
        final lv = _hitTestLegendStage(details.localPosition.dx, slotSize: slotW);
        if (lv == null) return;
        setState(() => _pinnedStage = _pinnedStage == lv ? null : lv);
      },
      child: RepaintBoundary(
        child: CustomPaint(
          size: const Size(totalW, legendH),
          painter: _SproutLegendPainter(
            palette: c,
            pinnedStage: _pinnedStage,
            hoveredStage: _hoveredLegendStage,
          ),
        ),
      ),
    );

    final interactiveLegend = widget.isDesktop
        ? MouseRegion(
            cursor: SystemMouseCursors.click,
            onHover: (event) {
              if (UiInteractionGate.instance.isBusy) return;
              final lv = _hitTestLegendStage(
                event.localPosition.dx,
                slotSize: slotW,
              );
              if (_hoveredLegendStage.value != lv) {
                _hoveredLegendStage.value = lv;
              }
            },
            onExit: (_) {
              if (_hoveredLegendStage.value != null) {
                _hoveredLegendStage.value = null;
              }
            },
            child: legendPaint,
          )
        : legendPaint;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '休眠',
          style: TextStyle(fontSize: 11, color: c.textTertiary),
        ),
        const SizedBox(width: 5),
        interactiveLegend,
        const SizedBox(width: 5),
        Text(
          '初绽',
          style: TextStyle(fontSize: 11, color: c.textTertiary),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    _ensurePrepared();
    final c = context.qingya;
    final weeks = _cachedWeeks;
    final selectedCell =
        (_selectedIdx != null && _selectedIdx! < _cells.length)
            ? _cells[_selectedIdx!]
            : null;

    final gridSection = LayoutBuilder(
      builder: (context, constraints) {
        const weekdayColWidth = 20.0;
        const monthHeaderH = 15.0;
        const monthHeaderGap = 6.0;
        final gap = widget.isDesktop ? 4.0 : 4.5;
        final availWidth =
            (constraints.maxWidth - weekdayColWidth).clamp(120.0, 1800.0);
        final maxCell = widget.isDesktop
            ? (availWidth >= 700 ? 27.0 : 22.0)
            : 26.0;
        var cell =
            ((availWidth - gap * (weeks - 1)) / weeks).clamp(10.0, maxCell);
        // 桌面等高卡片内同时受可用高度约束，杜绝任何窗口比例下的纵向溢出。
        if (constraints.maxHeight.isFinite) {
          final availGridH =
              (constraints.maxHeight - monthHeaderH - monthHeaderGap)
                  .clamp(70.0, 600.0);
          final cellByHeight = ((availGridH - gap * 6) / 7).clamp(10.0, maxCell);
          cell = math.min(cell, cellByHeight);
        }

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
              painter: _SproutCalendarPainter(
                weeks: weeks,
                cell: cell,
                gap: gap,
                cells: _cells,
                monthSeparators: _monthSeparators,
                selectedIdx: _selectedIdx,
                pinnedStage: _pinnedStage,
                hoveredIdx: _hoveredIdx,
                hoveredLegendStage: _hoveredLegendStage,
                repaint: _repaintNotifier,
                palette: c,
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
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(
                    left: weekdayColWidth,
                    bottom: monthHeaderGap,
                  ),
                  child: SizedBox(
                    height: monthHeaderH,
                    width: gridWidth,
                    child: Row(
                      children: [
                        for (var w = 0; w < weeks; w++) ...[
                          if (w > 0) SizedBox(width: gap),
                          SizedBox(
                            width: cell,
                            child: OverflowBox(
                              alignment: Alignment.centerLeft,
                              minWidth: 0,
                              maxWidth: math.max(42.0, cell),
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
    );

    return DashboardCard(
      title: '活跃日历',
      expandChild: widget.expandHeight,
      trailing: _buildTrailing(c),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.expandHeight) Expanded(child: gridSection) else gridSection,
          // 手机端轻点日期后展开清晰摘要条 + 一键查看日报
          if (!widget.isDesktop && selectedCell != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CustomPaint(
                      painter: _SingleSproutPainter(
                        stage: selectedCell.stage,
                        palette: c,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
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
          const SizedBox(height: 10),
          Row(
            children: [
              if (widget.isDesktop)
                Expanded(
                  child: AnimatedBuilder(
                    animation: _repaintNotifier,
                    builder: (_, __) {
                      final idx = _hoveredIdx.value;
                      final hovered = (idx != null && idx < _cells.length)
                          ? _cells[idx]
                          : null;
                      final focusStage =
                          _hoveredLegendStage.value ?? _pinnedStage;
                      final String text;
                      final bool emphasized;
                      if (hovered != null) {
                        text = _tipFor(hovered);
                        emphasized = true;
                      } else if (focusStage != null) {
                        text =
                            '${_stageNames[focusStage]} · ${_stageHints[focusStage]}（${_stageCounts[focusStage]} 天）';
                        emphasized = true;
                      } else {
                        text = '悬停查看单日形态与用量 · 点击下钻';
                        emphasized = false;
                      }
                      return Text(
                        text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: emphasized ? c.textPrimary : c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      );
                    },
                  ),
                )
              else
                Expanded(
                  child: Text(
                    _pinnedStage != null
                        ? '${_stageNames[_pinnedStage!]} · ${_stageCounts[_pinnedStage!]} 天'
                        : '点选日期预览形态 · 点击图例筛选',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: _pinnedStage != null
                          ? c.textPrimary
                          : c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
              const SizedBox(width: 8),
              _buildLegend(c),
            ],
          ),
        ],
      ),
    );
  }
}

/// 在归一化 20×20 坐标系内绘制 5 种区分度清晰的轻芽形态剪影。
void _drawSproutGlyph(
  Canvas canvas,
  Rect rect,
  int stage,
  QingyaPalette c, {
  double opacity = 1.0,
  bool showGlow = true,
}) {
  Color tint(Color base, [double alphaScale = 1.0]) {
    final a = (base.a * opacity * alphaScale).clamp(0.0, 1.0);
    return base.withValues(alpha: a);
  }

  Path leafBetween(Offset base, Offset tip, {double bend = 0.42}) {
    final mid = Offset((base.dx + tip.dx) / 2, (base.dy + tip.dy) / 2);
    final nx = -(tip.dy - base.dy);
    final ny = tip.dx - base.dx;
    return Path()
      ..moveTo(base.dx, base.dy)
      ..quadraticBezierTo(
        mid.dx + nx * bend,
        mid.dy + ny * bend,
        tip.dx,
        tip.dy,
      )
      ..quadraticBezierTo(
        mid.dx - nx * bend,
        mid.dy - ny * bend,
        base.dx,
        base.dy,
      )
      ..close();
  }

  Path blossomPath(Offset center, double rOuter, double rInner) {
    final path = Path();
    for (var i = 0; i < 8; i++) {
      final a = (i * 45 - 90) * math.pi / 180.0;
      final r = i.isEven ? rOuter : rInner;
      final p = Offset(
        center.dx + r * math.cos(a),
        center.dy + r * math.sin(a),
      );
      if (i == 0) {
        path.moveTo(p.dx, p.dy);
      } else {
        path.lineTo(p.dx, p.dy);
      }
    }
    return path..close();
  }

  canvas.save();
  canvas.translate(rect.left, rect.top);
  canvas.scale(rect.width / 20.0, rect.height / 20.0);

  switch (stage) {
    case 0:
      // 0 阶休眠种：安静小圆点，保持低视觉底噪。
      canvas.drawCircle(
        const Offset(10, 11.2),
        2.0,
        Paint()..color = tint(c.sproutDormant),
      );
      break;
    case 1:
      // 1 阶破土芽：直立饱满小芽苞 + 微弱土线。
      final bud = Path()
        ..moveTo(10, 5.8)
        ..cubicTo(13.2, 8.8, 13.4, 13.0, 10, 15.4)
        ..cubicTo(6.6, 13.0, 6.8, 8.8, 10, 5.8)
        ..close();
      canvas.drawPath(bud, Paint()..color = tint(c.sproutGerminate));
      canvas.drawLine(
        const Offset(7.4, 16.5),
        const Offset(12.6, 16.5),
        Paint()
          ..color = tint(c.sproutGerminate, 0.65)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.25
          ..strokeCap = StrokeCap.round,
      );
      break;
    case 2:
      // 2 阶初生嫩芽：短弧茎 + 单片斜展嫩叶。
      final stem = Path()
        ..moveTo(8.6, 16.8)
        ..quadraticBezierTo(8.7, 13.4, 9.8, 11.6);
      canvas.drawPath(
        stem,
        Paint()
          ..color = tint(c.sproutLeaf)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.7
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawPath(
        leafBetween(const Offset(9.2, 12.4), const Offset(15.8, 4.8), bend: 0.43),
        Paint()..color = tint(c.sproutLeaf),
      );
      break;
    case 3:
      // 3 阶抽枝展叶：轻芽标志性左右双叶对生剪影。
      canvas.drawLine(
        const Offset(10.0, 17.2),
        const Offset(10.0, 11.8),
        Paint()
          ..color = tint(c.sproutStem)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.7
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawPath(
        leafBetween(const Offset(9.4, 13.0), const Offset(3.0, 6.2), bend: 0.41),
        Paint()..color = tint(c.sproutTwinLeft),
      );
      canvas.drawPath(
        leafBetween(const Offset(10.5, 12.2), const Offset(17.2, 4.2), bend: 0.41),
        Paint()..color = tint(c.sproutTwinRight),
      );
      break;
    default:
      // 4 阶繁芽初绽：宽展双叶托举顶冠暖金四瓣小花。
      if (showGlow) {
        canvas.drawCircle(
          const Offset(10, 6.1),
          5.6,
          Paint()..color = tint(c.sproutBloomPetal, c.isDark ? 0.18 : 0.14),
        );
      }
      canvas.drawLine(
        const Offset(10.0, 17.4),
        const Offset(10.0, 9.4),
        Paint()
          ..color = tint(c.sproutTwinLeft)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawPath(
        leafBetween(const Offset(9.2, 15.2), const Offset(2.2, 9.6), bend: 0.43),
        Paint()..color = tint(c.sproutTwinLeft),
      );
      canvas.drawPath(
        leafBetween(const Offset(10.8, 15.2), const Offset(17.8, 9.6), bend: 0.43),
        Paint()..color = tint(c.sproutTwinRight),
      );
      canvas.drawPath(
        blossomPath(const Offset(10, 6.0), 4.7, 2.0),
        Paint()..color = tint(c.sproutBloomPetal),
      );
      canvas.drawCircle(
        const Offset(10, 6.0),
        1.4,
        Paint()..color = tint(c.sproutBloomCore),
      );
      break;
  }

  canvas.restore();
}

class _SproutCalendarPainter extends CustomPainter {
  _SproutCalendarPainter({
    required this.weeks,
    required this.cell,
    required this.gap,
    required this.cells,
    required this.monthSeparators,
    required this.selectedIdx,
    required this.pinnedStage,
    required this.hoveredIdx,
    required this.hoveredLegendStage,
    required Listenable repaint,
    required this.palette,
  }) : super(repaint: repaint);

  final int weeks;
  final double cell;
  final double gap;
  final List<_HeatmapCell> cells;
  final Set<int> monthSeparators;
  final int? selectedIdx;
  final int? pinnedStage;
  final ValueNotifier<int?> hoveredIdx;
  final ValueNotifier<int?> hoveredLegendStage;
  final QingyaPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    final step = cell + gap;
    final activeIdx = hoveredIdx.value ?? selectedIdx;
    final filterStage = hoveredLegendStage.value ?? pinnedStage;

    // 月份切换处绘制极淡虚线发丝分隔，形成植物手账节奏感。
    if (monthSeparators.isNotEmpty) {
      final sepPaint = Paint()
        ..color = palette.divider
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9;
      for (final w in monthSeparators) {
        final x = w * step - gap * 0.5;
        var y = 0.0;
        while (y < size.height) {
          final yEnd = math.min(y + 2.5, size.height);
          canvas.drawLine(Offset(x, y), Offset(x, yEnd), sepPaint);
          y += 5.5;
        }
      }
    }

    final streakPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = palette.sproutStreakBg.withValues(
        alpha: palette.isDark ? 0.07 : 0.06,
      );
    final ringPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.25
      ..color = palette.textPrimary;
    const cellRadius = Radius.circular(4.5);

    for (var w = 0; w < weeks; w++) {
      final left = w * step;
      for (var d = 0; d < 7; d++) {
        final idx = w * 7 + d;
        if (idx >= cells.length) continue;
        final item = cells[idx];
        if (item.future) continue;
        final top = d * step;
        final rect = Rect.fromLTWH(left, top, cell, cell);

        // 当前连续活跃区间的极轻底衬。
        if (item.inStreak) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect.inflate(0.8), cellRadius),
            streakPaint,
          );
        }

        final dim = filterStage != null && item.stage != filterStage;
        _drawSproutGlyph(
          canvas,
          rect,
          item.stage,
          palette,
          opacity: dim ? 0.16 : 1.0,
          showGlow: !dim && item.stage == 4,
        );

        if (idx == activeIdx) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect.deflate(0.4), cellRadius),
            ringPaint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SproutCalendarPainter oldDelegate) {
    return oldDelegate.weeks != weeks ||
        oldDelegate.cell != cell ||
        oldDelegate.gap != gap ||
        oldDelegate.selectedIdx != selectedIdx ||
        oldDelegate.pinnedStage != pinnedStage ||
        oldDelegate.palette != palette ||
        !identical(oldDelegate.cells, cells);
  }
}

class _SproutLegendPainter extends CustomPainter {
  _SproutLegendPainter({
    required this.palette,
    required this.pinnedStage,
    required this.hoveredStage,
  }) : super(repaint: hoveredStage);

  final QingyaPalette palette;
  final int? pinnedStage;
  final ValueNotifier<int?> hoveredStage;

  @override
  void paint(Canvas canvas, Size size) {
    final slotW = size.width / 5.0;
    final glyphSide = math.min(slotW - 1.5, size.height);
    final active = hoveredStage.value ?? pinnedStage;

    for (var lv = 0; lv < 5; lv++) {
      final rect = Rect.fromCenter(
        center: Offset((lv + 0.5) * slotW, size.height / 2),
        width: glyphSide,
        height: glyphSide,
      );
      if (active == lv) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect.inflate(1.2), const Radius.circular(4)),
          Paint()..color = palette.surfaceHover,
        );
      }
      _drawSproutGlyph(
        canvas,
        rect,
        lv,
        palette,
        opacity: (active == null || active == lv) ? 1.0 : 0.32,
        showGlow: false,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SproutLegendPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        oldDelegate.pinnedStage != pinnedStage;
  }
}

class _SingleSproutPainter extends CustomPainter {
  const _SingleSproutPainter({
    required this.stage,
    required this.palette,
  });

  final int stage;
  final QingyaPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    _drawSproutGlyph(
      canvas,
      Offset.zero & size,
      stage,
      palette,
      showGlow: stage == 4,
    );
  }

  @override
  bool shouldRepaint(covariant _SingleSproutPainter oldDelegate) {
    return oldDelegate.stage != stage || oldDelegate.palette != palette;
  }
}
