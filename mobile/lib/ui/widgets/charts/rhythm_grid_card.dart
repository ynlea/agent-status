import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 7×24 工作节律热力矩阵卡（借鉴 oh-my-cpa RhythmGrid）：
/// 按本地「星期一至日 × 00–23 时」聚合近 14 天小时数据，直观看清高频协作时段。
class RhythmGridCard extends StatefulWidget {
  const RhythmGridCard({
    super.key,
    required this.hourlyData,
    this.expandHeight = false,
  });

  final UsageBreakdown? hourlyData;
  final bool expandHeight;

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

    final activeUsage = (_activeDay != null && _activeHour != null)
        ? usageGrid[_activeDay!][_activeHour!]
        : null;
    final activeEvents = (_activeDay != null && _activeHour != null)
        ? eventsGrid[_activeDay!][_activeHour!]
        : null;

    final peakLabel = peakVal > 0 && peakDay >= 0
        ? '高峰 周${_dayNames[peakDay]} ${peakHour.toString().padLeft(2, '0')}:00'
        : '近 14 天';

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
                      // 顶部小时刻度
                      Padding(
                        padding: const EdgeInsets.only(left: labelW, bottom: 6),
                        child: SizedBox(
                          height: 14,
                          width: gridW,
                          child: Row(
                            children: [
                              for (var h = 0; h < 24; h++) ...[
                                if (h > 0) const SizedBox(width: gap),
                                SizedBox(
                                  width: cell,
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
                      for (var d = 0; d < 7; d++) ...[
                        if (d > 0) const SizedBox(height: gap),
                        Row(
                          children: [
                            SizedBox(
                              width: labelW,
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
                            for (var h = 0; h < 24; h++) ...[
                              if (h > 0) const SizedBox(width: gap),
                              Builder(
                                builder: (_) {
                                  final v = usageGrid[d][h];
                                  final ev = eventsGrid[d][h];
                                  final selected =
                                      _activeDay == d && _activeHour == h;
                                  final Color color;
                                  if (v <= 0 || peakVal <= 0) {
                                    color = c.heatmapUnrecorded;
                                  } else {
                                    final norm =
                                        math.sqrt((v / peakVal).clamp(0.0, 1.0));
                                    color = c.heatmapValueColor(norm);
                                  }
                                  final tip =
                                      '周${_dayNames[d]} ${h.toString().padLeft(2, '0')}:00 · ${v > 0 ? '${formatTokens(v, empty: '0')} · $ev 次' : '无记录'}';
                                  return MouseRegion(
                                    onEnter: (_) => setState(() {
                                      _activeDay = d;
                                      _activeHour = h;
                                    }),
                                    onExit: (_) => setState(() {
                                      if (_activeDay == d && _activeHour == h) {
                                        _activeDay = null;
                                        _activeHour = null;
                                      }
                                    }),
                                    child: GestureDetector(
                                      onTap: () => setState(() {
                                        if (_activeDay == d &&
                                            _activeHour == h) {
                                          _activeDay = null;
                                          _activeHour = null;
                                        } else {
                                          _activeDay = d;
                                          _activeHour = h;
                                        }
                                      }),
                                      child: Tooltip(
                                        message: tip,
                                        waitDuration:
                                            const Duration(milliseconds: 80),
                                        child: Container(
                                          width: cell,
                                          height: cell,
                                          decoration: BoxDecoration(
                                            color: color,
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
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  (_activeDay != null && _activeHour != null)
                      ? '周${_dayNames[_activeDay!]} ${_activeHour!.toString().padLeft(2, '0')}:00 · ${(activeUsage ?? 0) > 0 ? '${formatTokens(activeUsage, empty: '0')} · ${activeEvents ?? 0} 次' : '无记录'}'
                      : '按星期 × 小时分布（近 14 天）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: (_activeDay != null)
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
