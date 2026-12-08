import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../data/repo/live_refresh_coordinator.dart';
import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';

/// 7×24 工作节律热力矩阵卡：
/// - 桌面宽屏采用整块 CustomPaint 绘制 168 格矩阵 + 单个坐标悬停监听，滚动时零组件重建
/// - 手机窄屏保留固定左侧星期列与触控预览-再下钻交互，兼容窄屏横向流畅滑动
class RhythmGridCard extends StatefulWidget {
  const RhythmGridCard({
    super.key,
    required this.hourlyData,
    this.isDesktop,
    this.expandHeight = false,
    this.onSelectCell,
    this.onSelectWeekday,
    this.onSelectHour,
  });

  final UsageBreakdown? hourlyData;
  final bool? isDesktop;
  final bool expandHeight;
  final void Function(int weekday, int hour)? onSelectCell;
  final void Function(int weekday)? onSelectWeekday;
  final void Function(int hour)? onSelectHour;

  @override
  State<RhythmGridCard> createState() => _RhythmGridCardState();
}

typedef _RhythmCoord = ({int? day, int? hour});

class _RhythmGridCardState extends State<RhythmGridCard> {
  static const _dayNames = ['一', '二', '三', '四', '五', '六', '日'];

  // 手机端点击选中态；桌面端悬停走 ValueNotifier 局部重绘，不触发整卡 setState。
  int? _activeDay;
  int? _activeHour;
  final ValueNotifier<_RhythmCoord> _hover =
      ValueNotifier<_RhythmCoord>((day: null, hour: null));

  UsageBreakdown? _cachedData;
  late List<List<int>> _usageGrid;
  late List<List<int>> _eventsGrid;
  int _peakVal = 0;
  int _peakDay = -1;
  int _peakHour = -1;

  @override
  void initState() {
    super.initState();
    _rebuildGrid(force: true);
  }

  @override
  void didUpdateWidget(covariant RhythmGridCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.hourlyData, widget.hourlyData)) {
      _rebuildGrid(force: true);
    }
  }

  @override
  void dispose() {
    _hover.dispose();
    super.dispose();
  }

  DateTime? _parseHourKey(String raw) {
    final s = raw.trim().replaceFirst(' ', 'T');
    if (s.length < 13) return null;
    final y = int.tryParse(s.substring(0, 4));
    final m = int.tryParse(s.substring(5, 7));
    final d = int.tryParse(s.substring(8, 10));
    final h = int.tryParse(s.substring(11, 13));
    if (y == null || m == null || d == null || h == null) return null;
    return DateTime(y, m, d, h);
  }

  void _rebuildGrid({bool force = false}) {
    if (!force && identical(_cachedData, widget.hourlyData)) return;
    _cachedData = widget.hourlyData;
    final usageGrid = List.generate(7, (_) => List<int>.filled(24, 0));
    final eventsGrid = List.generate(7, (_) => List<int>.filled(24, 0));

    for (final g
        in widget.hourlyData?.groups ?? const <UsageBreakdownGroup>[]) {
      final dt = _parseHourKey(g.key);
      if (dt == null) continue;
      final d = (dt.weekday - 1).clamp(0, 6);
      final h = dt.hour.clamp(0, 23);
      usageGrid[d][h] += g.metrics.realUsage;
      eventsGrid[d][h] += g.metrics.eventCount;
    }

    var peakVal = 0;
    var peakDay = -1;
    var peakHour = -1;
    for (var d = 0; d < 7; d++) {
      for (var h = 0; h < 24; h++) {
        if (usageGrid[d][h] > peakVal) {
          peakVal = usageGrid[d][h];
          peakDay = d;
          peakHour = h;
        }
      }
    }

    _usageGrid = usageGrid;
    _eventsGrid = eventsGrid;
    _peakVal = peakVal;
    _peakDay = peakDay;
    _peakHour = peakHour;
  }

  Color _cellColorFor(QingyaPalette c, int v) {
    if (v <= 0 || _peakVal <= 0) return c.heatmapUnrecorded;
    final norm = math.sqrt((v / _peakVal).clamp(0.0, 1.0));
    return c.heatmapValueColor(norm);
  }

  String _summaryFor(int? day, int? hour) {
    if (day != null && hour != null) {
      final v = _usageGrid[day][hour];
      final ev = _eventsGrid[day][hour];
      return '周${_dayNames[day]} ${hour.toString().padLeft(2, '0')}:00 · '
          '${v > 0 ? '${formatTokens(v, empty: '0')} · $ev 次' : '无记录'}';
    }
    if (day != null) {
      var sumV = 0;
      var sumE = 0;
      for (var h = 0; h < 24; h++) {
        sumV += _usageGrid[day][h];
        sumE += _eventsGrid[day][h];
      }
      return '每周${_dayNames[day]} · '
          '${sumV > 0 ? '${formatTokens(sumV, empty: '0')} · $sumE 次' : '无记录'}';
    }
    if (hour != null) {
      var sumV = 0;
      var sumE = 0;
      for (var d = 0; d < 7; d++) {
        sumV += _usageGrid[d][hour];
        sumE += _eventsGrid[d][hour];
      }
      return '每日 ${hour.toString().padLeft(2, '0')}:00 · '
          '${sumV > 0 ? '${formatTokens(sumV, empty: '0')} · $sumE 次' : '无记录'}';
    }
    return '';
  }

  VoidCallback? _buildMobileDrillAction() {
    if (_activeDay != null && _activeHour != null) {
      if (widget.onSelectCell == null) return null;
      final d = _activeDay!;
      final h = _activeHour!;
      return () => widget.onSelectCell!(d, h);
    }
    if (_activeDay != null) {
      if (widget.onSelectWeekday == null) return null;
      final d = _activeDay!;
      return () => widget.onSelectWeekday!(d);
    }
    if (_activeHour != null) {
      if (widget.onSelectHour == null) return null;
      final h = _activeHour!;
      return () => widget.onSelectHour!(h);
    }
    return null;
  }

  void _handleMobileCellTap(int d, int h) {
    if (_activeDay == d && _activeHour == h) {
      widget.onSelectCell?.call(d, h);
      return;
    }
    setState(() {
      _activeDay = d;
      _activeHour = h;
    });
  }

  void _handleMobileWeekdayTap(int d) {
    if (_activeDay == d && _activeHour == null) {
      widget.onSelectWeekday?.call(d);
      return;
    }
    setState(() {
      _activeDay = d;
      _activeHour = null;
    });
  }

  void _handleMobileHourTap(int h) {
    if (_activeDay == null && _activeHour == h) {
      widget.onSelectHour?.call(h);
      return;
    }
    setState(() {
      _activeDay = null;
      _activeHour = h;
    });
  }

  bool _isMobileCellSelected(int d, int h) {
    if (_activeDay != null && _activeHour != null) {
      return _activeDay == d && _activeHour == h;
    }
    if (_activeDay != null) return _activeDay == d;
    if (_activeHour != null) return _activeHour == h;
    return false;
  }

  void _setHover(_RhythmCoord next) {
    final cur = _hover.value;
    if (cur.day == next.day && cur.hour == next.hour) return;
    _hover.value = next;
  }

  int? _hitAxisIndex(double pos, {required int count, required double cell, required double gap}) {
    final step = cell + gap;
    if (step <= 0 || pos < 0) return null;
    final idx = (pos / step).floor();
    if (idx < 0 || idx >= count) return null;
    if (pos - idx * step > cell) return null;
    return idx;
  }

  @override
  Widget build(BuildContext context) {
    _rebuildGrid();
    final c = context.qingya;
    final desktop = widget.isDesktop ?? isWideLayout(context);

    final peakLabel = _peakVal > 0 && _peakDay >= 0
        ? '高峰 周${_dayNames[_peakDay]} ${_peakHour.toString().padLeft(2, '0')}:00'
        : '近 14 天';
    final hasMobileSelection = _activeDay != null || _activeHour != null;
    final mobileSummary =
        hasMobileSelection ? _summaryFor(_activeDay, _activeHour) : '';
    final mobileDrillAction =
        hasMobileSelection ? _buildMobileDrillAction() : null;

    Widget buildMobileGrid() {
      const labelW = 28.0;
      const cell = 22.0;
      const gap = 4.0;
      const headerH = 24.0;
      const headerGap = 6.0;
      final gridW = cell * 24 + gap * 23;

      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: labelW,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: headerH + headerGap),
                for (var d = 0; d < 7; d++) ...[
                  if (d > 0) const SizedBox(height: gap),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _handleMobileWeekdayTap(d),
                    child: SizedBox(
                      width: labelW,
                      height: cell,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          _dayNames[d],
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: _activeDay == d && _activeHour == null
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: _activeDay == d && _activeHour == null
                                ? c.primary
                                : c.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              child: SizedBox(
                width: gridW,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      height: headerH,
                      child: Row(
                        children: [
                          for (var h = 0; h < 24; h++) ...[
                            if (h > 0) const SizedBox(width: gap),
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _handleMobileHourTap(h),
                              child: SizedBox(
                                width: cell,
                                height: headerH,
                                child: Center(
                                  child: Text(
                                    h.toString().padLeft(2, '0'),
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight:
                                          _activeDay == null && _activeHour == h
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                      color:
                                          _activeDay == null && _activeHour == h
                                              ? c.primary
                                              : c.textTertiary,
                                      fontFeatures: kTabularFigures,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: headerGap),
                    for (var d = 0; d < 7; d++) ...[
                      if (d > 0) const SizedBox(height: gap),
                      Row(
                        children: [
                          for (var h = 0; h < 24; h++) ...[
                            if (h > 0) const SizedBox(width: gap),
                            GestureDetector(
                              key: ValueKey('rhythm_cell_${d}_$h'),
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _handleMobileCellTap(d, h),
                              child: Container(
                                width: cell,
                                height: cell,
                                decoration: BoxDecoration(
                                  color: _cellColorFor(c, _usageGrid[d][h]),
                                  borderRadius: BorderRadius.circular(4),
                                  border: _isMobileCellSelected(d, h)
                                      ? Border.all(
                                          color: c.textPrimary,
                                          width: 1.5,
                                        )
                                      : null,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    }

    Widget buildDesktopGrid() {
      final flatColors = <Color>[
        for (var d = 0; d < 7; d++)
          for (var h = 0; h < 24; h++) _cellColorFor(c, _usageGrid[d][h]),
      ];

      return LayoutBuilder(
        builder: (context, constraints) {
          const labelW = 20.0;
          const gap = 3.0;
          const headerH = 16.0;
          const headerGap = 6.0;
          final availW = (constraints.maxWidth - labelW).clamp(120.0, 1200.0);
          final cell = ((availW - gap * 23) / 24).clamp(7.0, 20.0);
          final gridW = cell * 24 + gap * 23;
          final gridH = cell * 7 + gap * 6;

          return Center(
            child: SizedBox(
              width: labelW + gridW,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 顶部 24 小时刻度条：单监听按坐标反算小时列。
                  Padding(
                    padding: const EdgeInsets.only(
                      left: labelW,
                      bottom: headerGap,
                    ),
                    child: MouseRegion(
                      cursor: widget.onSelectHour != null
                          ? SystemMouseCursors.click
                          : SystemMouseCursors.basic,
                      onHover: (event) {
                        if (UiInteractionGate.instance.isBusy) return;
                        final h = _hitAxisIndex(
                          event.localPosition.dx,
                          count: 24,
                          cell: cell,
                          gap: gap,
                        );
                        _setHover((day: null, hour: h));
                      },
                      onExit: (_) => _setHover((day: null, hour: null)),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (details) {
                          if (widget.onSelectHour == null) return;
                          final h = _hitAxisIndex(
                            details.localPosition.dx,
                            count: 24,
                            cell: cell,
                            gap: gap,
                          );
                          if (h != null) widget.onSelectHour!(h);
                        },
                        child: SizedBox(
                          height: headerH,
                          width: gridW,
                          child: Row(
                            children: [
                              for (var h = 0; h < 24; h++) ...[
                                if (h > 0) const SizedBox(width: gap),
                                SizedBox(
                                  width: cell,
                                  height: headerH,
                                  child: (h == 0 ||
                                          h == 6 ||
                                          h == 12 ||
                                          h == 18 ||
                                          h == 23)
                                      ? OverflowBox(
                                          alignment: Alignment.centerLeft,
                                          maxWidth: 26,
                                          child: Text(
                                            h.toString().padLeft(2, '0'),
                                            style: TextStyle(
                                              fontSize: 10,
                                              color: c.textTertiary,
                                              fontFeatures: kTabularFigures,
                                            ),
                                          ),
                                        )
                                      : const SizedBox.shrink(),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: gridH,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // 左侧 7 行星期标签：单监听按坐标反算星期行。
                        MouseRegion(
                          cursor: widget.onSelectWeekday != null
                              ? SystemMouseCursors.click
                              : SystemMouseCursors.basic,
                          onHover: (event) {
                            if (UiInteractionGate.instance.isBusy) return;
                            final d = _hitAxisIndex(
                              event.localPosition.dy,
                              count: 7,
                              cell: cell,
                              gap: gap,
                            );
                            _setHover((day: d, hour: null));
                          },
                          onExit: (_) => _setHover((day: null, hour: null)),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapUp: (details) {
                              if (widget.onSelectWeekday == null) return;
                              final d = _hitAxisIndex(
                                details.localPosition.dy,
                                count: 7,
                                cell: cell,
                                gap: gap,
                              );
                              if (d != null) widget.onSelectWeekday!(d);
                            },
                            child: SizedBox(
                              width: labelW,
                              height: gridH,
                              child: Column(
                                children: [
                                  for (var d = 0; d < 7; d++) ...[
                                    if (d > 0) const SizedBox(height: gap),
                                    SizedBox(
                                      height: cell,
                                      child: Align(
                                        alignment: Alignment.centerLeft,
                                        child: Text(
                                          _dayNames[d],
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
                        ),
                        // 7×24 主矩阵：整块 CustomPaint 一次绘制，单监听按坐标反算格子。
                        MouseRegion(
                          cursor: widget.onSelectCell != null
                              ? SystemMouseCursors.click
                              : SystemMouseCursors.basic,
                          onHover: (event) {
                            if (UiInteractionGate.instance.isBusy) return;
                            final h = _hitAxisIndex(
                              event.localPosition.dx,
                              count: 24,
                              cell: cell,
                              gap: gap,
                            );
                            final d = _hitAxisIndex(
                              event.localPosition.dy,
                              count: 7,
                              cell: cell,
                              gap: gap,
                            );
                            if (d != null && h != null) {
                              _setHover((day: d, hour: h));
                            } else {
                              _setHover((day: null, hour: null));
                            }
                          },
                          onExit: (_) => _setHover((day: null, hour: null)),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapUp: (details) {
                              final h = _hitAxisIndex(
                                details.localPosition.dx,
                                count: 24,
                                cell: cell,
                                gap: gap,
                              );
                              final d = _hitAxisIndex(
                                details.localPosition.dy,
                                count: 7,
                                cell: cell,
                                gap: gap,
                              );
                              if (d != null && h != null) {
                                widget.onSelectCell?.call(d, h);
                              }
                            },
                            child: RepaintBoundary(
                              child: CustomPaint(
                                size: Size(gridW, gridH),
                                painter: _RhythmGridPainter(
                                  cell: cell,
                                  gap: gap,
                                  colors: flatColors,
                                  hover: _hover,
                                  highlightBorderColor: c.textPrimary,
                                ),
                              ),
                            ),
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
      );
    }

    return DashboardCard(
      title: '工作节律',
      expandChild: widget.expandHeight,
      trailing: Text(
        peakLabel,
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
          if (!desktop) buildMobileGrid() else buildDesktopGrid(),
          if (!desktop && hasMobileSelection) ...[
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
                      mobileSummary,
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
                  if (mobileDrillAction != null) ...[
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: mobileDrillAction,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text('查看详情 ›'),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: desktop
                    ? ValueListenableBuilder<_RhythmCoord>(
                        valueListenable: _hover,
                        builder: (_, coord, __) {
                          final active =
                              coord.day != null || coord.hour != null;
                          final text = active
                              ? _summaryFor(coord.day, coord.hour)
                              : '按星期 × 小时分布（近 14 天）';
                          return Text(
                            text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: active ? c.textPrimary : c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          );
                        },
                      )
                    : Text(
                        '左右滑动查看全天 · 点选格子预览',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
              ),
              const SizedBox(width: 8),
              Text(
                '少',
                style: TextStyle(fontSize: 11, color: c.textTertiary),
              ),
              const SizedBox(width: 5),
              for (final swatch in [
                c.heatmapUnrecorded,
                c.heatmapValueColor(0.25),
                c.heatmapValueColor(0.6),
                c.heatmapValueColor(1.0),
              ])
                Container(
                  width: 10,
                  height: 10,
                  margin: const EdgeInsets.symmetric(horizontal: 1.5),
                  decoration: BoxDecoration(
                    color: swatch,
                    borderRadius: BorderRadius.circular(2.5),
                  ),
                ),
              const SizedBox(width: 5),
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

class _RhythmGridPainter extends CustomPainter {
  _RhythmGridPainter({
    required this.cell,
    required this.gap,
    required this.colors,
    required this.hover,
    required this.highlightBorderColor,
  }) : super(repaint: hover);

  final double cell;
  final double gap;
  final List<Color> colors;
  final ValueNotifier<_RhythmCoord> hover;
  final Color highlightBorderColor;

  @override
  void paint(Canvas canvas, Size size) {
    final step = cell + gap;
    final fillPaint = Paint()..style = PaintingStyle.fill;
    final borderPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3
      ..color = highlightBorderColor;
    const radius = Radius.circular(2.5);
    final coord = hover.value;

    for (var d = 0; d < 7; d++) {
      final top = d * step;
      for (var h = 0; h < 24; h++) {
        final idx = d * 24 + h;
        final left = h * step;
        final rect = Rect.fromLTWH(left, top, cell, cell);
        fillPaint.color = colors[idx];
        canvas.drawRRect(RRect.fromRectAndRadius(rect, radius), fillPaint);

        final selected = (coord.day != null && coord.hour != null)
            ? (coord.day == d && coord.hour == h)
            : (coord.day != null
                ? coord.day == d
                : (coord.hour != null && coord.hour == h));
        if (selected) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect.deflate(0.65), radius),
            borderPaint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _RhythmGridPainter oldDelegate) {
    if (oldDelegate.cell != cell ||
        oldDelegate.gap != gap ||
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
