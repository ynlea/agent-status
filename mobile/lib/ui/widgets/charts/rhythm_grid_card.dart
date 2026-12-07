import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';

/// 7×24 工作节律热力矩阵卡（借鉴 oh-my-cpa RhythmGrid）：
/// 按本地「星期一至日 × 00–23 时」聚合近 14 天小时数据，直观看清高频协作时段。
/// - 桌面宽屏：悬停预览读数，单击格子/星期/小时直接打开洞察抽屉
/// - 手机窄屏：固定左侧星期列 + 舒适触控尺寸横向滚动，首次轻点预览并显示「查看详情 ›」，再次轻点进入抽屉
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

class _RhythmGridCardState extends State<RhythmGridCard> {
  static const _dayNames = ['一', '二', '三', '四', '五', '六', '日'];
  int? _activeDay;
  int? _activeHour;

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

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktop = widget.isDesktop ?? isWideLayout(context);
    final usageGrid = List.generate(7, (_) => List<int>.filled(24, 0));
    final eventsGrid = List.generate(7, (_) => List<int>.filled(24, 0));

    var peakVal = 0;
    var peakDay = -1;
    var peakHour = -1;

    for (final g in widget.hourlyData?.groups ?? const <UsageBreakdownGroup>[]) {
      final dt = _parseHourKey(g.key);
      if (dt == null) continue;
      final d = (dt.weekday - 1).clamp(0, 6);
      final h = dt.hour.clamp(0, 23);
      usageGrid[d][h] += g.metrics.realUsage;
      eventsGrid[d][h] += g.metrics.eventCount;
    }

    for (var d = 0; d < 7; d++) {
      for (var h = 0; h < 24; h++) {
        if (usageGrid[d][h] > peakVal) {
          peakVal = usageGrid[d][h];
          peakDay = d;
          peakHour = h;
        }
      }
    }

    Color cellColorFor(int v) {
      if (v <= 0 || peakVal <= 0) return c.heatmapUnrecorded;
      final norm = math.sqrt((v / peakVal).clamp(0.0, 1.0));
      return c.heatmapValueColor(norm);
    }

    String buildSelectionSummary() {
      if (_activeDay != null && _activeHour != null) {
        final v = usageGrid[_activeDay!][_activeHour!];
        final ev = eventsGrid[_activeDay!][_activeHour!];
        return '周${_dayNames[_activeDay!]} ${_activeHour!.toString().padLeft(2, '0')}:00 · '
            '${v > 0 ? '${formatTokens(v, empty: '0')} · $ev 次' : '无记录'}';
      }
      if (_activeDay != null) {
        final d = _activeDay!;
        var sumV = 0;
        var sumE = 0;
        for (var h = 0; h < 24; h++) {
          sumV += usageGrid[d][h];
          sumE += eventsGrid[d][h];
        }
        return '每周${_dayNames[d]} · '
            '${sumV > 0 ? '${formatTokens(sumV, empty: '0')} · $sumE 次' : '无记录'}';
      }
      if (_activeHour != null) {
        final h = _activeHour!;
        var sumV = 0;
        var sumE = 0;
        for (var d = 0; d < 7; d++) {
          sumV += usageGrid[d][h];
          sumE += eventsGrid[d][h];
        }
        return '每日 ${h.toString().padLeft(2, '0')}:00 · '
            '${sumV > 0 ? '${formatTokens(sumV, empty: '0')} · $sumE 次' : '无记录'}';
      }
      return '';
    }

    VoidCallback? buildDrillAction() {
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

    void handleMobileCellTap(int d, int h) {
      if (_activeDay == d && _activeHour == h) {
        widget.onSelectCell?.call(d, h);
        return;
      }
      setState(() {
        _activeDay = d;
        _activeHour = h;
      });
    }

    void handleMobileWeekdayTap(int d) {
      if (_activeDay == d && _activeHour == null) {
        widget.onSelectWeekday?.call(d);
        return;
      }
      setState(() {
        _activeDay = d;
        _activeHour = null;
      });
    }

    void handleMobileHourTap(int h) {
      if (_activeDay == null && _activeHour == h) {
        widget.onSelectHour?.call(h);
        return;
      }
      setState(() {
        _activeDay = null;
        _activeHour = h;
      });
    }

    bool isCellSelected(int d, int h) {
      if (_activeDay != null && _activeHour != null) {
        return _activeDay == d && _activeHour == h;
      }
      if (_activeDay != null) return _activeDay == d;
      if (_activeHour != null) return _activeHour == h;
      return false;
    }

    final peakLabel = peakVal > 0 && peakDay >= 0
        ? '高峰 周${_dayNames[peakDay]} ${peakHour.toString().padLeft(2, '0')}:00'
        : '近 14 天';
    final hasSelection = _activeDay != null || _activeHour != null;
    final selectionSummary = hasSelection ? buildSelectionSummary() : '';
    final drillAction = hasSelection ? buildDrillAction() : null;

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
          // 左侧固定星期列，保证横向滑动查看 24 小时时始终对齐行标签。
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
                    onTap: () => handleMobileWeekdayTap(d),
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
                              onTap: () => handleMobileHourTap(h),
                              child: SizedBox(
                                width: cell,
                                height: headerH,
                                child: Center(
                                  child: (h % 2 == 0 ||
                                          h == 23 ||
                                          (_activeDay == null &&
                                              _activeHour == h))
                                      ? Text(
                                          h.toString().padLeft(2, '0'),
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: (_activeDay == null &&
                                                    _activeHour == h)
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                            color: (_activeDay == null &&
                                                    _activeHour == h)
                                                ? c.primary
                                                : c.textTertiary,
                                            fontFeatures: kTabularFigures,
                                          ),
                                        )
                                      : const SizedBox.shrink(),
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
                              onTap: () => handleMobileCellTap(d, h),
                              child: Container(
                                width: cell,
                                height: cell,
                                decoration: BoxDecoration(
                                  color: cellColorFor(usageGrid[d][h]),
                                  borderRadius: BorderRadius.circular(4),
                                  border: isCellSelected(d, h)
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
          if (!desktop)
            buildMobileGrid()
          else
            LayoutBuilder(
              builder: (context, constraints) {
                const labelW = 20.0;
                const gap = 3.0;
                final availW =
                    (constraints.maxWidth - labelW).clamp(120.0, 1200.0);
                final cell = ((availW - gap * 23) / 24).clamp(7.0, 20.0);
                final gridW = cell * 24 + gap * 23;

                return Center(
                  child: SizedBox(
                    width: labelW + gridW,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 顶部小时刻度（点击任意小时列可查看该时刻周一至周日对比）
                        Padding(
                          padding:
                              const EdgeInsets.only(left: labelW, bottom: 6),
                          child: SizedBox(
                            height: 16,
                            width: gridW,
                            child: Row(
                              children: [
                                for (var h = 0; h < 24; h++) ...[
                                  if (h > 0) const SizedBox(width: gap),
                                  SizedBox(
                                    width: cell,
                                    height: 16,
                                    child: MouseRegion(
                                      cursor: widget.onSelectHour != null
                                          ? SystemMouseCursors.click
                                          : SystemMouseCursors.basic,
                                      child: GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap: widget.onSelectHour != null
                                            ? () => widget.onSelectHour!(h)
                                            : null,
                                        child: Tooltip(
                                          message:
                                              '查看每日 ${h.toString().padLeft(2, '0')}:00 汇总',
                                          waitDuration:
                                              const Duration(milliseconds: 120),
                                          child: (h == 0 ||
                                                  h == 6 ||
                                                  h == 12 ||
                                                  h == 18 ||
                                                  h == 23)
                                              ? OverflowBox(
                                                  alignment:
                                                      Alignment.centerLeft,
                                                  maxWidth: 26,
                                                  child: Text(
                                                    h
                                                        .toString()
                                                        .padLeft(2, '0'),
                                                    style: TextStyle(
                                                      fontSize: 10,
                                                      color: c.textTertiary,
                                                      fontFeatures:
                                                          kTabularFigures,
                                                    ),
                                                  ),
                                                )
                                              : const SizedBox.shrink(),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                        for (var d = 0; d < 7; d++) ...[
                          if (d > 0) const SizedBox(height: gap),
                          Row(
                            children: [
                              SizedBox(
                                width: labelW,
                                height: cell,
                                child: MouseRegion(
                                  cursor: widget.onSelectWeekday != null
                                      ? SystemMouseCursors.click
                                      : SystemMouseCursors.basic,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: widget.onSelectWeekday != null
                                        ? () => widget.onSelectWeekday!(d)
                                        : null,
                                    child: Tooltip(
                                      message: '查看每周${_dayNames[d]} 24 小时汇总',
                                      waitDuration:
                                          const Duration(milliseconds: 120),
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
                                  ),
                                ),
                              ),
                              for (var h = 0; h < 24; h++) ...[
                                if (h > 0) const SizedBox(width: gap),
                                Builder(
                                  builder: (_) {
                                    final v = usageGrid[d][h];
                                    final ev = eventsGrid[d][h];
                                    final selected = isCellSelected(d, h);
                                    final tip =
                                        '周${_dayNames[d]} ${h.toString().padLeft(2, '0')}:00 · ${v > 0 ? '${formatTokens(v, empty: '0')} · $ev 次' : '无记录'}';
                                    return MouseRegion(
                                      cursor: widget.onSelectCell != null
                                          ? SystemMouseCursors.click
                                          : SystemMouseCursors.basic,
                                      onEnter: (_) => setState(() {
                                        _activeDay = d;
                                        _activeHour = h;
                                      }),
                                      onExit: (_) => setState(() {
                                        if (_activeDay == d &&
                                            _activeHour == h) {
                                          _activeDay = null;
                                          _activeHour = null;
                                        }
                                      }),
                                      child: GestureDetector(
                                        onTap: () {
                                          setState(() {
                                            _activeDay = d;
                                            _activeHour = h;
                                          });
                                          widget.onSelectCell?.call(d, h);
                                        },
                                        child: Tooltip(
                                          message: tip,
                                          waitDuration:
                                              const Duration(milliseconds: 80),
                                          child: Container(
                                            width: cell,
                                            height: cell,
                                            decoration: BoxDecoration(
                                              color: cellColorFor(v),
                                              borderRadius:
                                                  BorderRadius.circular(2.5),
                                              border: selected
                                                  ? Border.all(
                                                      color: c.textPrimary,
                                                      width: 1.3,
                                                    )
                                                  : null,
                                            ),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          // 手机端选中格子/星期/小时后展开摘要预览条与明确的下钻入口，避免误触直接弹抽屉。
          if (!desktop && hasSelection) ...[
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
                      selectionSummary,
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
                  if (drillAction != null) ...[
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: drillAction,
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
                child: Text(
                  desktop && hasSelection
                      ? selectionSummary
                      : (desktop
                          ? '按星期 × 小时分布（近 14 天）'
                          : '左右滑动查看全天 · 点选格子预览'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: (desktop && hasSelection)
                        ? c.textPrimary
                        : c.textTertiary,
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
