import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:syncfusion_flutter_charts/charts.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/model_icon.dart';

enum _MiniChartMetric { tokens, cost, ttft, tps }

/// 单维度洞察的轻量趋势图（支持在词元 / 费用 / 首字延时 / 生成速度间切换）。
class InsightMiniTrendChart extends StatefulWidget {
  const InsightMiniTrendChart({
    super.key,
    required this.title,
    required this.groups,
    required this.byHour,
  });

  final String title;
  final List<UsageBreakdownGroup> groups;
  final bool byHour;

  @override
  State<InsightMiniTrendChart> createState() => _InsightMiniTrendChartState();
}

class _InsightMiniTrendChartState extends State<InsightMiniTrendChart> {
  _MiniChartMetric _metric = _MiniChartMetric.tokens;

  String _shortLabel(String key) {
    if (widget.byHour && key.length >= 13) {
      return '${key.substring(11, 13)}:00';
    }
    if (key.length >= 10) {
      return key.substring(5, 10);
    }
    return key;
  }

  double _val(UsageMetrics m) => switch (_metric) {
        _MiniChartMetric.tokens => m.realUsage.toDouble(),
        _MiniChartMetric.cost => m.estimatedCostUsd ?? 0,
        _MiniChartMetric.ttft => (m.avgTtftMs ?? 0).toDouble(),
        _MiniChartMetric.tps => m.avgTps ?? 0,
      };

  String _fmt(double v) => switch (_metric) {
        _MiniChartMetric.tokens => formatTokens(v.round(), empty: '0'),
        _MiniChartMetric.cost => formatUsd(v),
        _MiniChartMetric.ttft => formatTtftMs(v.round()),
        _MiniChartMetric.tps => formatTps(v),
      };

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final hasTtft = widget.groups.any((g) => (g.metrics.avgTtftMs ?? 0) > 0);
    final hasTps = widget.groups.any((g) => (g.metrics.avgTps ?? 0) > 0);
    final color = switch (_metric) {
      _MiniChartMetric.tokens => c.primary,
      _MiniChartMetric.cost => c.working,
      _MiniChartMetric.ttft => c.agentOpencode,
      _MiniChartMetric.tps => c.done,
    };

    final options = <(_MiniChartMetric, String)>[
      (_MiniChartMetric.tokens, '词元'),
      (_MiniChartMetric.cost, '费用'),
      if (hasTtft) (_MiniChartMetric.ttft, '延时'),
      if (hasTps) (_MiniChartMetric.tps, '速度'),
    ];
    if (!options.any((e) => e.$1 == _metric)) {
      _metric = _MiniChartMetric.tokens;
    }

    final toggle = SegmentedToggle<_MiniChartMetric>(
      compact: true,
      value: _metric,
      options: options,
      onChanged: (v) => setState(() => _metric = v),
    );
    // 窄屏且指标项超过 2 个时将切换栏挪到标题下方，避免挤压标题。
    final toggleInBody = !isWideLayout(context) && options.length > 2;

    // 按指标与时间窗重建图表状态，规避 Syncfusion SplineAreaSeries 复用同列表数据源时残留旧量级贝塞尔控制点的问题。
    final chartKey = ValueKey<Object>((
      _metric,
      widget.byHour,
      widget.groups.length,
      widget.groups.isEmpty ? '' : widget.groups.first.key,
      widget.groups.isEmpty ? '' : widget.groups.last.key,
    ));

    final chartBody = widget.groups.isEmpty
        ? SizedBox(
            height: 120,
            child: Center(
              child: Text(
                '当前时间窗内暂无趋势数据',
                style: TextStyle(fontSize: 12.5, color: c.textTertiary),
              ),
            ),
          )
        : SizedBox(
            height: 178,
            child: SfCartesianChart(
              key: chartKey,
              margin: const EdgeInsets.only(top: 6, right: 6),
              plotAreaBorderWidth: 0,
              primaryXAxis: CategoryAxis(
                majorGridLines: const MajorGridLines(width: 0),
                axisLine: AxisLine(color: c.hairline, width: 0.8),
                majorTickLines: const MajorTickLines(size: 0),
                labelStyle: TextStyle(
                  fontSize: 10.5,
                  color: c.textTertiary,
                  fontFeatures: kTabularFigures,
                ),
              ),
              primaryYAxis: NumericAxis(
                minimum: 0,
                majorGridLines: MajorGridLines(
                  color: c.hairline,
                  width: 0.7,
                  dashArray: const <double>[3, 3],
                ),
                axisLine: const AxisLine(width: 0),
                majorTickLines: const MajorTickLines(size: 0),
                axisLabelFormatter: (details) => ChartAxisLabel(
                  _metric == _MiniChartMetric.cost
                      ? '\$${formatAxisNumber(details.value.toDouble())}'
                      : formatAxisNumber(details.value.toDouble()),
                  TextStyle(
                    fontSize: 10.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              tooltipBehavior: TooltipBehavior(
                enable: true,
                color: c.cardElevated,
                borderColor: c.hairline,
                borderWidth: 1,
                builder: (dynamic data, _, __, ___, ____) {
                  final g = data as UsageBreakdownGroup;
                  return Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          g.key,
                          style: TextStyle(
                            fontSize: 11,
                            color: c.textTertiary,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _fmt(_val(g.metrics)),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
              series: <CartesianSeries<UsageBreakdownGroup, String>>[
                SplineAreaSeries<UsageBreakdownGroup, String>(
                  dataSource: widget.groups,
                  xValueMapper: (g, _) => _shortLabel(g.key),
                  yValueMapper: (g, _) => _val(g.metrics),
                  color: color.withValues(alpha: 0.16),
                  borderColor: color,
                  borderWidth: 2,
                  borderDrawMode: BorderDrawMode.top,
                  splineType: SplineType.monotonic,
                  markerSettings: MarkerSettings(
                    isVisible: widget.groups.length <= 16,
                    height: 5,
                    width: 5,
                    borderColor: color,
                    color: c.card,
                  ),
                  animationDuration: 360,
                ),
              ],
            ),
          );

    return DashboardCard(
      title: widget.title,
      trailing: toggleInBody ? null : toggle,
      child: toggleInBody
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: toggle,
                ),
                const SizedBox(height: 10),
                chartBody,
              ],
            )
          : chartBody,
    );
  }
}

class DualTrendPoint {
  const DualTrendPoint({
    required this.label,
    required this.curr,
    required this.prev,
    this.prevLabel = '',
  });

  final String label;
  final String prevLabel;
  final double curr;
  final double prev;
}

DateTime? _parseInsightBucketSlot(String rawKey, bool byHour) {
  final k = rawKey.trim();
  if (k.length < 10) return null;
  final y = int.tryParse(k.substring(0, 4));
  final m = int.tryParse(k.substring(5, 7));
  final d = int.tryParse(k.substring(8, 10));
  if (y == null || m == null || d == null) return null;
  if (!byHour) {
    return DateTime.utc(y, m, d);
  }
  if (k.length < 13) return DateTime.utc(y, m, d);
  final h = int.tryParse(k.substring(11, 13));
  if (h == null) return null;
  return DateTime.utc(y, m, d, h);
}

DateTime _floorInsightSlot(DateTime dt, bool byHour) {
  final local = dt.toLocal();
  return DateTime.utc(
    local.year,
    local.month,
    local.day,
    byHour ? local.hour : 0,
  );
}

int _insightSlotDiff(DateTime start, DateTime end, bool byHour) {
  final diff = end.difference(start);
  return byHour ? diff.inHours : diff.inDays;
}

DateTime _addInsightSlots(DateTime base, int count, bool byHour) {
  return base.add(byHour ? Duration(hours: count) : Duration(days: count));
}

String _formatInsightSlotLabel(
  DateTime slot, {
  required bool byHour,
  required bool multiDayHour,
}) {
  final mm = slot.month.toString().padLeft(2, '0');
  final dd = slot.day.toString().padLeft(2, '0');
  if (byHour) {
    final hh = slot.hour.toString().padLeft(2, '0');
    return multiDayHour ? '$mm-$dd $hh:00' : '$hh:00';
  }
  return '$mm-$dd';
}

/// 将稀疏的本期与上期趋势桶按相对时间槽位（天/小时偏移）对齐：
/// - 两条曲线按各自周期起点的偏移量一一对齐，缺失桶自动补 0
/// - X 轴始终按本期时间单调递增，不会因上期桶数更多而回跳到上期日期
List<DualTrendPoint> alignDualComparePoints({
  required List<UsageBreakdownGroup> current,
  required List<UsageBreakdownGroup> previous,
  required bool byHour,
  bool byCost = false,
  DateTime? currentFrom,
  DateTime? currentTo,
  DateTime? previousFrom,
  DateTime? previousTo,
}) {
  double valOf(UsageMetrics? m) {
    if (m == null) return 0;
    return byCost ? (m.estimatedCostUsd ?? 0) : m.realUsage.toDouble();
  }

  if (current.isEmpty && previous.isEmpty) return const [];

  final currMap = <DateTime, double>{};
  final prevMap = <DateTime, double>{};
  DateTime? cMin;
  DateTime? cMax;
  DateTime? pMin;
  DateTime? pMax;

  for (final g in current) {
    final slot = _parseInsightBucketSlot(g.key, byHour);
    if (slot == null) continue;
    currMap[slot] = (currMap[slot] ?? 0) + valOf(g.metrics);
    if (cMin == null || slot.isBefore(cMin)) cMin = slot;
    if (cMax == null || slot.isAfter(cMax)) cMax = slot;
  }
  for (final g in previous) {
    final slot = _parseInsightBucketSlot(g.key, byHour);
    if (slot == null) continue;
    prevMap[slot] = (prevMap[slot] ?? 0) + valOf(g.metrics);
    if (pMin == null || slot.isBefore(pMin)) pMin = slot;
    if (pMax == null || slot.isAfter(pMax)) pMax = slot;
  }

  // 兜底：若键值均非标准日期/小时格式，保持单调编号而不倒跳。
  if (currMap.isEmpty && prevMap.isEmpty) {
    final len = math.max(current.length, previous.length);
    return [
      for (var i = 0; i < len; i++)
        DualTrendPoint(
          label: i < current.length ? current[i].key : '#${i + 1}',
          prevLabel: i < previous.length ? previous[i].key : '',
          curr: i < current.length ? valOf(current[i].metrics) : 0,
          prev: i < previous.length ? valOf(previous[i].metrics) : 0,
        ),
    ];
  }

  late DateTime currStart;
  if (currentFrom != null) {
    currStart = _floorInsightSlot(currentFrom, byHour);
    if (cMin != null && cMin.isBefore(currStart)) {
      currStart = cMin;
    }
  } else if (cMin != null) {
    currStart = cMin;
  } else {
    // 仅有上期数据时，将 X 轴顺延至上期之后的相邻周期，避免回跳旧日期。
    currStart = _addInsightSlots(pMax!, 1, byHour);
  }

  late DateTime prevStart;
  if (previousFrom != null) {
    prevStart = _floorInsightSlot(previousFrom, byHour);
    if (pMin != null && pMin.isBefore(prevStart)) {
      prevStart = pMin;
    }
  } else if (pMin != null) {
    if (currentFrom != null && currentTo != null) {
      final expectedSpan = math.max(
        1,
        _insightSlotDiff(
              _floorInsightSlot(currentFrom, byHour),
              _floorInsightSlot(currentTo, byHour),
              byHour,
            ) +
            1,
      );
      final shifted = _addInsightSlots(currStart, -expectedSpan, byHour);
      final prevWindowEnd = _addInsightSlots(currStart, -1, byHour);
      if (!pMin.isBefore(shifted) && !pMax!.isAfter(prevWindowEnd)) {
        prevStart = shifted;
      } else {
        prevStart = pMin;
      }
    } else {
      prevStart = pMin;
    }
  } else {
    prevStart = currStart;
  }

  var slotCount = 1;
  if (currentTo != null) {
    final diff = _insightSlotDiff(
      currStart,
      _floorInsightSlot(currentTo, byHour),
      byHour,
    );
    if (diff + 1 > slotCount) slotCount = diff + 1;
  }
  if (cMax != null) {
    final diff = _insightSlotDiff(currStart, cMax, byHour);
    if (diff + 1 > slotCount) slotCount = diff + 1;
  }
  if (previousFrom != null && previousTo != null) {
    final diff = _insightSlotDiff(
      prevStart,
      _floorInsightSlot(previousTo, byHour),
      byHour,
    );
    if (diff + 1 > slotCount) slotCount = diff + 1;
  }
  if (pMax != null) {
    final diff = _insightSlotDiff(prevStart, pMax, byHour);
    if (diff + 1 > slotCount) slotCount = diff + 1;
  }

  final maxSlots = byHour ? 96 : 180;
  slotCount = slotCount.clamp(1, maxSlots);
  final multiDayHour = byHour && slotCount > 24;

  return [
    for (var i = 0; i < slotCount; i++)
      () {
        final cSlot = _addInsightSlots(currStart, i, byHour);
        final pSlot = _addInsightSlots(prevStart, i, byHour);
        return DualTrendPoint(
          label: _formatInsightSlotLabel(
            cSlot,
            byHour: byHour,
            multiDayHour: multiDayHour,
          ),
          prevLabel: prevMap.isNotEmpty || previousFrom != null
              ? _formatInsightSlotLabel(
                  pSlot,
                  byHour: byHour,
                  multiDayHour: multiDayHour,
                )
              : '',
          curr: currMap[cSlot] ?? 0,
          prev: prevMap[pSlot] ?? 0,
        );
      }(),
  ];
}

/// 周期异动「本期对比上期」双线重叠折线图（实线=本期，虚线=上期）。
class InsightDualCompareChart extends StatefulWidget {
  const InsightDualCompareChart({
    super.key,
    required this.current,
    required this.previous,
    required this.byHour,
    this.currentFrom,
    this.currentTo,
    this.previousFrom,
    this.previousTo,
  });

  final List<UsageBreakdownGroup> current;
  final List<UsageBreakdownGroup> previous;
  final bool byHour;
  final DateTime? currentFrom;
  final DateTime? currentTo;
  final DateTime? previousFrom;
  final DateTime? previousTo;

  @override
  State<InsightDualCompareChart> createState() =>
      _InsightDualCompareChartState();
}

class _InsightDualCompareChartState extends State<InsightDualCompareChart> {
  bool _byCost = false;

  List<DualTrendPoint> _align() {
    return alignDualComparePoints(
      current: widget.current,
      previous: widget.previous,
      byHour: widget.byHour,
      byCost: _byCost,
      currentFrom: widget.currentFrom,
      currentTo: widget.currentTo,
      previousFrom: widget.previousFrom,
      previousTo: widget.previousTo,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final pts = _align();

    return DashboardCard(
      title: '本期与上期趋势对比',
      trailing: SegmentedToggle<bool>(
        compact: true,
        value: _byCost,
        options: const [(false, '词元'), (true, '费用')],
        onChanged: (v) => setState(() => _byCost = v),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _LegendDot(color: c.primary, label: '本期'),
              const SizedBox(width: 14),
              _LegendDot(
                color: c.textTertiary,
                label: '上期',
                dashed: true,
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (pts.isEmpty)
            SizedBox(
              height: 120,
              child: Center(
                child: Text(
                  '暂无可对比趋势桶',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                ),
              ),
            )
          else
            SizedBox(
              height: 176,
              child: SfCartesianChart(
                key: ValueKey<Object>((
                  _byCost,
                  widget.byHour,
                  pts.length,
                  pts.first.label,
                  pts.last.label,
                )),
                margin: const EdgeInsets.only(top: 4, right: 6),
                plotAreaBorderWidth: 0,
                primaryXAxis: CategoryAxis(
                  majorGridLines: const MajorGridLines(width: 0),
                  axisLine: AxisLine(color: c.hairline, width: 0.8),
                  majorTickLines: const MajorTickLines(size: 0),
                  labelStyle: TextStyle(
                    fontSize: 10.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                primaryYAxis: NumericAxis(
                  minimum: 0,
                  majorGridLines: MajorGridLines(
                    color: c.hairline,
                    width: 0.7,
                    dashArray: const <double>[3, 3],
                  ),
                  axisLine: const AxisLine(width: 0),
                  majorTickLines: const MajorTickLines(size: 0),
                  axisLabelFormatter: (d) => ChartAxisLabel(
                    _byCost
                        ? '\$${formatAxisNumber(d.value.toDouble())}'
                        : formatAxisNumber(d.value.toDouble()),
                    TextStyle(
                      fontSize: 10.5,
                      color: c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
                tooltipBehavior: TooltipBehavior(
                  enable: true,
                  color: c.cardElevated,
                  borderColor: c.hairline,
                  borderWidth: 1,
                  builder: (dynamic data, _, __, ___, ____) {
                    final p = data as DualTrendPoint;
                    String fmt(double v) => _byCost
                        ? formatUsd(v)
                        : formatTokens(v.round(), empty: '0');
                    final headerLabel =
                        p.prevLabel.isNotEmpty && p.prevLabel != p.label
                            ? '本期 ${p.label} · 上期 ${p.prevLabel}'
                            : p.label;
                    return Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            headerLabel,
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '本期 ${fmt(p.curr)}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.primary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            '上期 ${fmt(p.prev)}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textSecondary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
                series: <CartesianSeries<DualTrendPoint, String>>[
                  SplineAreaSeries<DualTrendPoint, String>(
                    name: '本期',
                    dataSource: pts,
                    xValueMapper: (p, _) => p.label,
                    yValueMapper: (p, _) => p.curr,
                    color: c.primary.withValues(alpha: 0.14),
                    borderColor: c.primary,
                    borderWidth: 2,
                    borderDrawMode: BorderDrawMode.top,
                    splineType: SplineType.monotonic,
                    animationDuration: 360,
                  ),
                  SplineSeries<DualTrendPoint, String>(
                    name: '上期',
                    dataSource: pts,
                    xValueMapper: (p, _) => p.label,
                    yValueMapper: (p, _) => p.prev,
                    color: c.textTertiary,
                    width: 1.6,
                    dashArray: const <double>[4, 3],
                    splineType: SplineType.monotonic,
                    animationDuration: 360,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({
    required this.color,
    required this.label,
    this.dashed = false,
  });

  final Color color;
  final String label;
  final bool dashed;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (dashed)
          Row(
            children: [
              Container(width: 5, height: 2, color: color),
              const SizedBox(width: 2),
              Container(width: 5, height: 2, color: color),
            ],
          )
        else
          Container(
            width: 12,
            height: 2.5,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(fontSize: 11.5, color: c.textSecondary),
        ),
      ],
    );
  }
}

/// 24 小时柱状分布图（用于设备活跃分布、单日 24 小时时间轴、工作节律单星期汇总）。
class InsightHourProfileChart extends StatelessWidget {
  const InsightHourProfileChart({
    super.key,
    required this.title,
    required this.hours,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final List<UsageBreakdownGroup> hours;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    var peakVal = 0;
    var peakKey = '';
    for (final g in hours) {
      if (g.metrics.realUsage > peakVal) {
        peakVal = g.metrics.realUsage;
        peakKey = g.key;
      }
    }

    return DashboardCard(
      title: title,
      subtitle: subtitle,
      trailing: peakVal > 0
          ? Text(
              '高峰 $peakKey:00 · ${formatTokens(peakVal)}',
              style: TextStyle(
                fontSize: 11.5,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            )
          : null,
      child: SizedBox(
        height: 168,
        child: SfCartesianChart(
          margin: const EdgeInsets.only(top: 6, right: 6),
          plotAreaBorderWidth: 0,
          primaryXAxis: CategoryAxis(
            interval: 4,
            majorGridLines: const MajorGridLines(width: 0),
            axisLine: AxisLine(color: c.hairline, width: 0.8),
            majorTickLines: const MajorTickLines(size: 0),
            labelStyle: TextStyle(
              fontSize: 10,
              color: c.textTertiary,
              fontFeatures: kTabularFigures,
            ),
          ),
          primaryYAxis: NumericAxis(
            majorGridLines: MajorGridLines(
              color: c.hairline,
              width: 0.7,
              dashArray: const <double>[3, 3],
            ),
            axisLine: const AxisLine(width: 0),
            majorTickLines: const MajorTickLines(size: 0),
            axisLabelFormatter: (d) => ChartAxisLabel(
              formatAxisNumber(d.value.toDouble()),
              TextStyle(
                fontSize: 10,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
          tooltipBehavior: TooltipBehavior(
            enable: true,
            color: c.cardElevated,
            borderColor: c.hairline,
            borderWidth: 1,
            builder: (dynamic data, _, __, ___, ____) {
              final g = data as UsageBreakdownGroup;
              return Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${g.key}:00 – ${g.key}:59',
                      style: TextStyle(
                        fontSize: 11,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${formatTokens(g.metrics.realUsage, empty: '0')} · ${g.metrics.eventCount} 次',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    if (g.metrics.estimatedCostUsd != null &&
                        g.metrics.estimatedCostUsd! > 0)
                      Text(
                        formatUsd(
                          g.metrics.estimatedCostUsd,
                          priced: g.metrics.priced,
                        ),
                        style: TextStyle(
                          fontSize: 11,
                          color: c.textSecondary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
          series: <CartesianSeries<UsageBreakdownGroup, String>>[
            ColumnSeries<UsageBreakdownGroup, String>(
              dataSource: hours,
              xValueMapper: (g, _) => g.key,
              yValueMapper: (g, _) => g.metrics.realUsage.toDouble(),
              pointColorMapper: (g, _) => g.key == peakKey && peakVal > 0
                  ? c.primary
                  : c.primary.withValues(alpha: 0.45),
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(3)),
              width: 0.72,
              animationDuration: 340,
            ),
          ],
        ),
      ),
    );
  }
}

/// 周一至周日 7 柱分布图（用于工作节律整小时列点击，区分工作日与周末）。
class InsightWeekdayProfileChart extends StatelessWidget {
  const InsightWeekdayProfileChart({
    super.key,
    required this.title,
    required this.weekdays,
  });

  final String title;
  final List<UsageBreakdownGroup> weekdays;

  static const _labels = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

  String _label(String key) {
    final idx = int.tryParse(key) ?? 0;
    return _labels[idx.clamp(0, 6)];
  }

  bool _isWeekend(String key) => (int.tryParse(key) ?? 0) >= 5;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return DashboardCard(
      title: title,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _LegendDot(color: c.primary, label: '工作日'),
          const SizedBox(width: 10),
          _LegendDot(color: c.working, label: '周末'),
        ],
      ),
      child: SizedBox(
        height: 164,
        child: SfCartesianChart(
          margin: const EdgeInsets.only(top: 6, right: 6),
          plotAreaBorderWidth: 0,
          primaryXAxis: CategoryAxis(
            majorGridLines: const MajorGridLines(width: 0),
            axisLine: AxisLine(color: c.hairline, width: 0.8),
            majorTickLines: const MajorTickLines(size: 0),
            labelStyle: TextStyle(fontSize: 11, color: c.textSecondary),
          ),
          primaryYAxis: NumericAxis(
            majorGridLines: MajorGridLines(
              color: c.hairline,
              width: 0.7,
              dashArray: const <double>[3, 3],
            ),
            axisLine: const AxisLine(width: 0),
            majorTickLines: const MajorTickLines(size: 0),
            axisLabelFormatter: (d) => ChartAxisLabel(
              formatAxisNumber(d.value.toDouble()),
              TextStyle(
                fontSize: 10,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
          tooltipBehavior: TooltipBehavior(
            enable: true,
            color: c.cardElevated,
            borderColor: c.hairline,
            borderWidth: 1,
          ),
          series: <CartesianSeries<UsageBreakdownGroup, String>>[
            ColumnSeries<UsageBreakdownGroup, String>(
              name: '词元',
              dataSource: weekdays,
              xValueMapper: (g, _) => _label(g.key),
              yValueMapper: (g, _) => g.metrics.realUsage.toDouble(),
              pointColorMapper: (g, _) =>
                  _isWeekend(g.key) ? c.working : c.primary,
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(4)),
              width: 0.56,
              animationDuration: 340,
            ),
          ],
        ),
      ),
    );
  }
}

/// 横向占比列表卡（复用在模型 / 渠道 / 项目 / 设备交叉拆解中）。
class InsightShareListCard extends StatelessWidget {
  const InsightShareListCard({
    super.key,
    required this.title,
    required this.dimension,
    required this.groups,
    this.maxRows = 6,
  });

  final String title;
  final String dimension;
  final List<UsageBreakdownGroup> groups;
  final int maxRows;

  String _formatName(String raw) {
    final k = raw.trim();
    if (k.isEmpty) return '未命名';
    if (dimension == 'agent') return agentDisplayName(k);
    if (dimension == 'project') {
      final parts = k.split('\x1f');
      final rawPath = parts.length > 1 ? parts[1] : k;
      final segs = rawPath
          .replaceAll('\\', '/')
          .split('/')
          .where((e) => e.isNotEmpty)
          .toList();
      return segs.isEmpty ? rawPath : segs.last;
    }
    return k;
  }

  String? _subLabel(String raw) {
    if (dimension != 'project') return null;
    final parts = raw.split('\x1f');
    if (parts.length > 1 && parts.first.trim().isNotEmpty) {
      return parts.first.trim();
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final shown = groups.take(maxRows).toList();
    if (shown.isEmpty) return const SizedBox.shrink();
    final total = math.max(
      1,
      groups.fold<int>(0, (acc, g) => acc + g.metrics.realUsage),
    );
    final maxVal = math.max(
      1,
      shown.fold<int>(0, (acc, g) => math.max(acc, g.metrics.realUsage)),
    );

    return DashboardCard(
      title: title,
      trailing: Text(
        '${groups.length} 项',
        style: TextStyle(
          fontSize: 11.5,
          color: c.textTertiary,
          fontFeatures: kTabularFigures,
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 380;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < shown.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                Builder(
                  builder: (_) {
                    final g = shown[i];
                    final share = g.metrics.realUsage / total;
                    final barRatio =
                        (g.metrics.realUsage / maxVal).clamp(0.03, 1.0);
                    final barColor = dimension == 'agent'
                        ? c.agentColor(g.key)
                        : c.chartSeries[i % c.chartSeries.length];
                    final sub = _subLabel(g.key);
                    final hasCost = g.metrics.estimatedCostUsd != null &&
                        g.metrics.estimatedCostUsd! > 0;
                    final pctText = '${(share * 100).toStringAsFixed(0)}%';
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (compact)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (dimension == 'agent')
                                Padding(
                                  padding: const EdgeInsets.only(top: 1),
                                  child: AgentIcon(agent: g.key, size: 14),
                                )
                              else if (dimension == 'model')
                                Padding(
                                  padding: const EdgeInsets.only(top: 1),
                                  child: ModelIcon(
                                    model: g.key,
                                    size: 14,
                                    fallbackColor: barColor,
                                  ),
                                )
                              else
                                Padding(
                                  padding: const EdgeInsets.only(top: 5),
                                  child: Container(
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      color: barColor,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      _formatName(g.key),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w500,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    if (sub != null) ...[
                                      const SizedBox(height: 1),
                                      Text(
                                        sub,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: c.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Text(
                                    formatTokens(
                                      g.metrics.realUsage,
                                      empty: '0',
                                    ),
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: c.textPrimary,
                                      fontFeatures: kTabularFigures,
                                    ),
                                  ),
                                  const SizedBox(height: 1),
                                  Text(
                                    hasCost
                                        ? '${formatUsd(g.metrics.estimatedCostUsd, priced: g.metrics.priced)} · $pctText'
                                        : pctText,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: c.textTertiary,
                                      fontFeatures: kTabularFigures,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          )
                        else
                          Row(
                            children: [
                              if (dimension == 'agent')
                                AgentIcon(agent: g.key, size: 14)
                              else if (dimension == 'model')
                                ModelIcon(
                                  model: g.key,
                                  size: 14,
                                  fallbackColor: barColor,
                                )
                              else
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: barColor,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Row(
                                  children: [
                                    Flexible(
                                      flex: 3,
                                      child: Text(
                                        _formatName(g.key),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w500,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                    ),
                                    if (sub != null) ...[
                                      const SizedBox(width: 6),
                                      Flexible(
                                        flex: 2,
                                        child: Text(
                                          sub,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                formatTokens(g.metrics.realUsage, empty: '0'),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                              if (hasCost) ...[
                                const SizedBox(width: 6),
                                Text(
                                  formatUsd(
                                    g.metrics.estimatedCostUsd,
                                    priced: g.metrics.priced,
                                  ),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: c.textSecondary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ],
                              const SizedBox(width: 6),
                              SizedBox(
                                width: 38,
                                child: Text(
                                  pctText,
                                  textAlign: TextAlign.right,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: c.textTertiary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        const SizedBox(height: 5),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(2),
                          child: SizedBox(
                            height: 4,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                ColoredBox(color: c.surfaceSubtle),
                                FractionallySizedBox(
                                  alignment: Alignment.centerLeft,
                                  widthFactor: barRatio,
                                  child: ColoredBox(color: barColor),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// 长上下文档位分布卡（常规 / >128k / >200k 触发次数与费用占比）。
class InsightPromptTiersCard extends StatelessWidget {
  const InsightPromptTiersCard({
    super.key,
    required this.tiers,
  });

  final List<UsagePromptTierStat> tiers;

  @override
  Widget build(BuildContext context) {
    if (tiers.isEmpty) return const SizedBox.shrink();
    final c = context.qingya;
    final totalEvents = math.max(
      1,
      tiers.fold<int>(0, (acc, t) => acc + t.eventCount),
    );
    final longEvents = tiers
        .where((t) => t.tier > 0)
        .fold<int>(0, (acc, t) => acc + t.eventCount);
    final longRatio = longEvents / totalEvents;

    Color colorForTier(int tier) => switch (tier) {
          0 => c.primary,
          1 => c.working,
          _ => c.confirm,
        };

    return DashboardCard(
      title: '上下文阶梯分布',
      trailing: Text(
        longEvents > 0
            ? '超长阶梯 ${(longRatio * 100).toStringAsFixed(1)}%'
            : '全部在常规档',
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          color: longEvents > 0 ? c.working : c.done,
          fontFeatures: kTabularFigures,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(QingyaRadius.xs),
            child: SizedBox(
              height: 10,
              child: Row(
                children: [
                  for (final t in tiers)
                    if (t.eventCount > 0)
                      Expanded(
                        flex: math.max(1, t.eventCount),
                        child: Container(
                          margin: const EdgeInsets.only(right: 2),
                          color: colorForTier(t.tier),
                        ),
                      ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 380;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < tiers.length; i++) ...[
                    if (i > 0) SizedBox(height: compact ? 9 : 7),
                    if (compact)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: colorForTier(tiers[i].tier),
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  tiers[i].label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: c.textPrimary,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                formatTokens(tiers[i].realUsage, empty: '0'),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                              if (tiers[i].estimatedCostUsd != null &&
                                  tiers[i].estimatedCostUsd! > 0) ...[
                                const SizedBox(width: 6),
                                Text(
                                  formatUsd(tiers[i].estimatedCostUsd),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: c.textSecondary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 2),
                          Padding(
                            padding: const EdgeInsets.only(left: 15),
                            child: Text(
                              '${tiers[i].eventCount} 次（${(tiers[i].eventCount / totalEvents * 100).toStringAsFixed(1)}%）',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: c.textTertiary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ),
                        ],
                      )
                    else
                      Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: colorForTier(tiers[i].tier),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              tiers[i].label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: c.textPrimary,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${tiers[i].eventCount} 次 (${(tiers[i].eventCount / totalEvents * 100).toStringAsFixed(1)}%)',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textSecondary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            formatTokens(tiers[i].realUsage, empty: '0'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          if (tiers[i].estimatedCostUsd != null &&
                              tiers[i].estimatedCostUsd! > 0) ...[
                            const SizedBox(width: 8),
                            Text(
                              formatUsd(tiers[i].estimatedCostUsd),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: c.textSecondary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ],
                        ],
                      ),
                  ],
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

/// 关联重度会话卡（点选任意会话可在当前抽屉内继续下钻会话详情）。
class InsightTopSessionsCard extends StatelessWidget {
  const InsightTopSessionsCard({
    super.key,
    required this.title,
    required this.sessions,
    required this.onTapSession,
  });

  final String title;
  final List<SessionHistoryItem> sessions;
  final ValueChanged<SessionHistoryItem> onTapSession;

  @override
  Widget build(BuildContext context) {
    if (sessions.isEmpty) return const SizedBox.shrink();
    final c = context.qingya;

    return DashboardCard(
      title: title,
      trailing: Text(
        '前 ${sessions.length} 个',
        style: TextStyle(
          fontSize: 11.5,
          color: c.textTertiary,
          fontFeatures: kTabularFigures,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < sessions.length; i++) ...[
            if (i > 0) Divider(height: 14, color: c.divider),
            InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              onTap: () => onTapSession(sessions[i]),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                child: Row(
                  children: [
                    Container(
                      width: 22,
                      height: 22,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '${i + 1}',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            sessions[i].title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${agentDisplayName(sessions[i].agent)} · ${sessions[i].machineName} · ${sessions[i].turnCount} 轮',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          formatUsd(
                            sessions[i].metrics.estimatedCostUsd,
                            priced: sessions[i].metrics.priced,
                          ),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          formatTokens(
                            sessions[i].metrics.realUsage,
                            empty: '0',
                          ),
                          style: TextStyle(
                            fontSize: 11,
                            color: c.textTertiary,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: c.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
