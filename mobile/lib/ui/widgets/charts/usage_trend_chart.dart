import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:syncfusion_flutter_charts/charts.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';

enum UsageTrendMetric { tokens, cost, events, hitRate, tps, ttft }

enum UsageTrendStyle { area, bar, stackedArea, stackedAgent }

class UsageTrendPoint {
  const UsageTrendPoint({
    required this.label,
    required this.title,
    required this.metrics,
    this.byAgent = const {},
  });

  final String label;
  final String title;
  final UsageMetrics metrics;
  final Map<String, UsageMetrics> byAgent;

  double valueOf(UsageTrendMetric metric) => switch (metric) {
        UsageTrendMetric.tokens => metrics.realUsage.toDouble(),
        UsageTrendMetric.cost => metrics.estimatedCostUsd ?? 0.0,
        UsageTrendMetric.events => metrics.eventCount.toDouble(),
        UsageTrendMetric.hitRate => ((metrics.cacheHitRate ?? 0.0) * 100.0),
        UsageTrendMetric.tps => metrics.avgTps ?? 0.0,
        UsageTrendMetric.ttft => (metrics.avgTtftMs ?? 0).toDouble(),
      };

  double agentValueOf(String agent, UsageTrendMetric metric) {
    final m = byAgent[agent];
    if (m == null) return 0;
    return switch (metric) {
      UsageTrendMetric.tokens => m.realUsage.toDouble(),
      UsageTrendMetric.cost => m.estimatedCostUsd ?? 0.0,
      UsageTrendMetric.events => m.eventCount.toDouble(),
      UsageTrendMetric.hitRate => ((m.cacheHitRate ?? 0.0) * 100.0),
      UsageTrendMetric.tps => m.avgTps ?? 0.0,
      UsageTrendMetric.ttft => (m.avgTtftMs ?? 0).toDouble(),
    };
  }
}

/// 将服务端返回的本地时区时间桶映射到前端槽位。
List<UsageTrendPoint> buildUsageTrendPoints({
  required UsageBreakdown? trend,
  required UsageBreakdown? agentTrend,
  required bool byHour,
  required bool bucketed,
  required List<DateTime> slots,
}) {
  final raw = trend?.groups ?? const <UsageBreakdownGroup>[];
  final byKey = <String, UsageMetrics>{for (final g in raw) g.key: g.metrics};

  final agentByKey = <String, Map<String, UsageMetrics>>{};
  for (final g in agentTrend?.groups ?? const <UsageBreakdownGroup>[]) {
    final sep = g.key.indexOf('|');
    if (sep <= 0 || sep >= g.key.length - 1) continue;
    final bucket = g.key.substring(0, sep);
    final agent = g.key.substring(sep + 1).toLowerCase();
    (agentByKey[bucket] ??= <String, UsageMetrics>{})[agent] = g.metrics;
  }

  String localHourKey(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}T${t.hour.toString().padLeft(2, '0')}';

  String localDayKey(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  UsageMetrics lookupSlot(DateTime slot) {
    final key = byHour ? localHourKey(slot) : localDayKey(slot);
    return byKey[key] ?? const UsageMetrics();
  }

  Map<String, UsageMetrics> lookupAgents(DateTime slot) {
    final key = byHour ? localHourKey(slot) : localDayKey(slot);
    return agentByKey[key] ?? const {};
  }

  UsageMetrics sumMetrics(Iterable<UsageMetrics> list) {
    var input = 0, output = 0, reason = 0, cw = 0, ch = 0, real = 0, events = 0;
    var totalDur = 0;
    double cost = 0;
    double saved = 0;
    var hasCost = false;
    var hasSaved = false;
    var priced = false;
    var ttftWeightedSum = 0.0;
    var ttftCount = 0;
    var streamTpsWeightedSum = 0.0;
    var streamTpsCount = 0;
    var wholeTpsWeightedSum = 0.0;
    var wholeTpsCount = 0;
    double? peakTps;

    for (final m in list) {
      input += m.inputTokens;
      output += m.outputTokens;
      reason += m.reasoningTokens;
      cw += m.cacheWriteTokens;
      ch += m.cacheHitTokens;
      real += m.realUsage;
      events += m.eventCount;
      totalDur += m.totalDurationMs;
      if (m.estimatedCostUsd != null) {
        cost += m.estimatedCostUsd!;
        hasCost = true;
      }
      if (m.cacheSavedUsd != null && m.cacheSavedUsd! > 0) {
        saved += m.cacheSavedUsd!;
        hasSaved = true;
      }
      if (m.priced) priced = true;
      if (m.avgTtftMs != null && m.avgTtftMs! > 0) {
        final w = m.ttftCount > 0 ? m.ttftCount : 1;
        ttftWeightedSum += m.avgTtftMs! * w;
        ttftCount += w;
      }
      if (m.avgTps != null && m.avgTps! > 0) {
        final w = m.tpsCount > 0 ? m.tpsCount : 1;
        if (m.tpsMode == 'stream') {
          streamTpsWeightedSum += m.avgTps! * w;
          streamTpsCount += w;
        } else {
          wholeTpsWeightedSum += m.avgTps! * w;
          wholeTpsCount += w;
        }
      }
      if (m.peakTps != null &&
          m.peakTps! > 0 &&
          (peakTps == null || m.peakTps! > peakTps)) {
        peakTps = m.peakTps;
      }
    }
    final denom = ch + cw + input;
    double? avgTps;
    var tpsMode = '';
    var tpsCount = 0;
    if (streamTpsCount > 0) {
      avgTps = streamTpsWeightedSum / streamTpsCount;
      tpsMode = 'stream';
      tpsCount = streamTpsCount;
    } else if (wholeTpsCount > 0) {
      avgTps = wholeTpsWeightedSum / wholeTpsCount;
      tpsMode = 'whole';
      tpsCount = wholeTpsCount;
    }
    return UsageMetrics(
      inputTokens: input,
      outputTokens: output,
      reasoningTokens: reason,
      cacheWriteTokens: cw,
      cacheHitTokens: ch,
      realUsage: real,
      cacheHitRate: denom > 0 ? ch / denom : null,
      estimatedCostUsd: hasCost ? cost : null,
      cacheSavedUsd: hasSaved ? saved : null,
      eventCount: events,
      priced: priced,
      avgTtftMs: ttftCount > 0 ? (ttftWeightedSum / ttftCount).round() : null,
      ttftCount: ttftCount,
      avgTps: avgTps,
      peakTps: peakTps,
      tpsMode: tpsMode,
      tpsCount: tpsCount,
      totalDurationMs: totalDur,
    );
  }

  DateTime? parseDay(String k) {
    if (k.length < 10) return null;
    final y = int.tryParse(k.substring(0, 4));
    final m = int.tryParse(k.substring(5, 7));
    final d = int.tryParse(k.substring(8, 10));
    if (y == null || m == null || d == null) return null;
    return DateTime(y, m, d);
  }

  if (bucketed) {
    final dataDays = <DateTime>[];
    for (final e in byKey.entries) {
      final m = e.value;
      if (m.realUsage <= 0 && m.eventCount <= 0 && m.inputTokens <= 0) continue;
      final parsed = parseDay(e.key);
      if (parsed != null) dataDays.add(parsed);
    }
    if (dataDays.isEmpty) return const [];
    dataDays.sort();
    var start =
        DateTime(dataDays.first.year, dataDays.first.month, dataDays.first.day);
    for (var i = 1; i < dataDays.length; i++) {
      if (dataDays[i].difference(dataDays[i - 1]).inDays > 30) {
        start = DateTime(dataDays[i].year, dataDays[i].month, dataDays[i].day);
      }
    }
    final now = DateTime.now();
    final endDay = DateTime(now.year, now.month, now.day);
    final totalDays = endDay.difference(start).inDays + 1;
    final bucketCount = math.min(20, math.max(1, totalDays));
    final starts = [
      for (var i = 0; i < bucketCount; i++)
        start.add(Duration(days: (i * totalDays / bucketCount).floor())),
    ];
    final lastEnd = endDay.add(const Duration(days: 1));
    final out = <UsageTrendPoint>[];
    for (var i = 0; i < starts.length; i++) {
      final bStart = starts[i];
      final bEnd = i + 1 < starts.length ? starts[i + 1] : lastEnd;
      final list = <UsageMetrics>[];
      final agentBuckets = <String, List<UsageMetrics>>{};
      var day = bStart;
      while (day.isBefore(bEnd)) {
        final m = lookupSlot(day);
        if (m.realUsage > 0 || m.eventCount > 0) list.add(m);
        for (final entry in lookupAgents(day).entries) {
          (agentBuckets[entry.key] ??= <UsageMetrics>[]).add(entry.value);
        }
        day = day.add(const Duration(days: 1));
      }
      final endLabel = bEnd.subtract(const Duration(days: 1));
      out.add(
        UsageTrendPoint(
          label: '${bStart.month}/${bStart.day}',
          title: '${localDayKey(bStart)} ~ ${localDayKey(endLabel)}',
          metrics: sumMetrics(list),
          byAgent: {
            for (final e in agentBuckets.entries) e.key: sumMetrics(e.value),
          },
        ),
      );
    }
    return out;
  }

  final hasRepeatedHourLabel = byHour && slots.length > 24;
  return [
    for (final slot in slots)
      UsageTrendPoint(
        label: byHour
            ? (hasRepeatedHourLabel
                ? '${slot.month.toString().padLeft(2, '0')}-${slot.day.toString().padLeft(2, '0')} '
                    '${slot.hour.toString().padLeft(2, '0')}:00'
                : '${slot.hour.toString().padLeft(2, '0')}:00')
            : '${slot.month.toString().padLeft(2, '0')}-${slot.day.toString().padLeft(2, '0')}',
        title: byHour
            ? '${slot.month.toString().padLeft(2, '0')}-${slot.day.toString().padLeft(2, '0')} '
                '${slot.hour.toString().padLeft(2, '0')}:00'
            : localDayKey(slot),
        metrics: lookupSlot(slot),
        byAgent: lookupAgents(slot),
      ),
  ];
}

/// Syncfusion 交互式多指标主趋势图：
/// - 支持平滑面积 / 质感柱状 / 按代理堆叠流 / 按代理堆叠柱 4 种视觉形态
/// - 桌面鼠标悬停与移动端触控均驱动十字准星浮层（Trackball）+ 均值参考虚线 + 双击/捏合缩放
class UsageTrendChartCard extends StatefulWidget {
  const UsageTrendChartCard({
    super.key,
    required this.points,
    required this.title,
    this.subtitle,
    this.height = 230,
    this.allowControls = true,
    this.showMetricTabs = true,
    this.expandHeight = false,
    this.initialStyle = UsageTrendStyle.area,
    this.initialMetric = UsageTrendMetric.tokens,
    this.metric,
    this.onMetricChanged,
  });

  final List<UsageTrendPoint> points;
  final String title;
  final String? subtitle;
  final double height;
  final bool allowControls;

  /// 是否显示内部指标切换栏（当由外部联动指标卡控制时可关闭以去重）。
  final bool showMetricTabs;
  final bool expandHeight;
  final UsageTrendStyle initialStyle;
  final UsageTrendMetric initialMetric;

  /// 受控指标：传入后图表随外部选中指标卡实时切换。
  final UsageTrendMetric? metric;
  final ValueChanged<UsageTrendMetric>? onMetricChanged;

  @override
  State<UsageTrendChartCard> createState() => _UsageTrendChartCardState();
}

class _UsageTrendChartCardState extends State<UsageTrendChartCard> {
  late UsageTrendStyle _style;
  late UsageTrendMetric _metric;
  final Set<String> _focusedAgents = <String>{};
  bool _animateNext = true;
  bool _disarmScheduled = false;
  String _lastSlotSignature = '';
  final ZoomPanBehavior _zoomPan = ZoomPanBehavior(
    enablePinching: true,
    enablePanning: true,
    enableDoubleTapZooming: true,
    enableMouseWheelZooming: false,
  );

  String _slotSignature(List<UsageTrendPoint> points) {
    if (points.isEmpty) return '';
    return '${points.length}|${points.first.label}|${points.last.label}';
  }

  void _armAnimation() {
    _animateNext = true;
    _scheduleDisarm();
  }

  void _scheduleDisarm() {
    if (_disarmScheduled) return;
    _disarmScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _disarmScheduled = false;
      if (mounted) _animateNext = false;
    });
  }

  @override
  void initState() {
    super.initState();
    _style = widget.initialStyle;
    _metric = widget.metric ?? widget.initialMetric;
    _lastSlotSignature = _slotSignature(widget.points);
    _scheduleDisarm();
  }

  @override
  void didUpdateWidget(covariant UsageTrendChartCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextSig = _slotSignature(widget.points);
    final metricChanged = widget.metric != null && widget.metric != _metric;
    if (metricChanged) {
      _metric = widget.metric!;
      _armAnimation();
    } else if (nextSig != _lastSlotSignature) {
      // 仅在切换时间范围/槽位结构时播放入场动画，同时间窗的静默增量刷新原地更新不重播动画。
      _lastSlotSignature = nextSig;
      _armAnimation();
    }
  }

  void _selectMetric(UsageTrendMetric next) {
    if (next == _metric) return;
    _armAnimation();
    setState(() => _metric = next);
    widget.onMetricChanged?.call(next);
  }

  void _toggleLegendAgent(String agent) {
    _armAnimation();
    setState(() {
      if (_focusedAgents.contains(agent)) {
        _focusedAgents.remove(agent);
      } else {
        _focusedAgents.add(agent);
      }
    });
  }

  bool get _hasAgentData =>
      widget.points.any((p) => p.byAgent.values.any((m) => m.realUsage > 0));

  String _formatVal(double v) => switch (_metric) {
        UsageTrendMetric.tokens => formatTokens(v.round(), empty: '0'),
        UsageTrendMetric.cost => formatUsd(v),
        UsageTrendMetric.events => '${v.round()} 次',
        UsageTrendMetric.hitRate => '${v.toStringAsFixed(1)}%',
        UsageTrendMetric.tps => formatTps(v),
        UsageTrendMetric.ttft => formatTtftMs(v.round()),
      };

  String _formatAxis(double v) => switch (_metric) {
        UsageTrendMetric.tokens => formatAxisNumber(v),
        UsageTrendMetric.cost =>
          v <= 0 ? '\$0' : '\$${v.toStringAsFixed(v < 1 ? 2 : 1)}',
        UsageTrendMetric.events => formatAxisNumber(v),
        UsageTrendMetric.hitRate => '${v.round()}%',
        UsageTrendMetric.tps => v <= 0 ? '0' : '${v.round()}/s',
        UsageTrendMetric.ttft => v <= 0
            ? '0'
            : (v < 1000
                ? '${v.round()}ms'
                : '${(v / 1000).toStringAsFixed(v >= 10000 ? 0 : 1)}s'),
      };

  List<String> _orderedAgents() {
    final totals = <String, double>{};
    for (final p in widget.points) {
      for (final e in p.byAgent.entries) {
        final v = e.value.realUsage.toDouble();
        if (v > 0 || e.value.eventCount > 0) {
          totals[e.key] = (totals[e.key] ?? 0) + v;
        }
      }
    }
    final list = totals.keys.toList()
      ..sort((a, b) => (totals[b] ?? 0).compareTo(totals[a] ?? 0));
    return list.take(6).toList();
  }

  ({double total, double peak, double avg, int activeSlots}) _computeStats() {
    double total = 0;
    double peak = 0;
    int activeSlots = 0;
    for (final p in widget.points) {
      final v = p.valueOf(_metric);
      total += v;
      if (v > peak) peak = v;
      if (v > 0) activeSlots++;
    }
    final avg = activeSlots > 0 ? total / activeSlots : 0.0;
    return (total: total, peak: peak, avg: avg, activeSlots: activeSlots);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final canStack = _hasAgentData &&
        _metric != UsageTrendMetric.hitRate &&
        _metric != UsageTrendMetric.tps &&
        _metric != UsageTrendMetric.ttft;
    final effectiveStyle =
        ((_style == UsageTrendStyle.stackedAgent ||
                    _style == UsageTrendStyle.stackedArea) &&
                !canStack)
            ? UsageTrendStyle.area
            : _style;

    final isStacked = effectiveStyle == UsageTrendStyle.stackedAgent ||
        effectiveStyle == UsageTrendStyle.stackedArea;
    final agents = isStacked ? _orderedAgents() : const <String>[];
    final activeAgents = _focusedAgents.isEmpty
        ? agents
        : agents.where(_focusedAgents.contains).toList();
    final chartAgents = activeAgents.isEmpty ? agents : activeAgents;
    final stats = _computeStats();
    final accent = switch (_metric) {
      UsageTrendMetric.tokens => c.primary,
      UsageTrendMetric.cost => c.agentOpencode,
      UsageTrendMetric.events => c.agentPi,
      UsageTrendMetric.hitRate => c.done,
      UsageTrendMetric.tps => c.agentCodex,
      UsageTrendMetric.ttft => c.working,
    };

    final chartArea = widget.points.isEmpty
        ? Center(
            child: Text(
              '暂无趋势数据',
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          )
        : _buildChart(
            c,
            style: effectiveStyle,
            accent: accent,
            agents: chartAgents,
            stats: stats,
          );

    final wide = isWideLayout(context);
    final peakAvgText =
        '峰值 ${_formatVal(stats.peak)} · 均值 ${_formatVal(stats.avg)}';
    final styleToggle = _ChartStyleIconToggle(
      value: effectiveStyle,
      canStack: canStack,
      onChanged: (v) {
        _armAnimation();
        setState(() => _style = v);
      },
    );

    return DashboardCard(
      title: widget.title,
      subtitle: widget.subtitle,
      expandChild: widget.expandHeight,
      trailing: widget.allowControls
          ? (wide
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.points.isNotEmpty) ...[
                      Text(
                        peakAvgText,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                      const SizedBox(width: 10),
                    ],
                    styleToggle,
                  ],
                )
              : styleToggle)
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: widget.expandHeight ? MainAxisSize.max : MainAxisSize.min,
        children: [
          // 手机窄屏将峰值/均值摘要移至图表上方独立一行，避免挤压顶栏标题或发生横向溢出。
          if (!wide && widget.allowControls && widget.points.isNotEmpty) ...[
            Text(
              peakAvgText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (widget.allowControls && widget.showMetricTabs) ...[
            // 极简下划线指标切换条（Vercel 风格，取代成排边框药丸）
            Container(
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.divider)),
              ),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _UnderlineMetricTab(
                      label: '真实用量',
                      selected: _metric == UsageTrendMetric.tokens,
                      onTap: () => _selectMetric(UsageTrendMetric.tokens),
                    ),
                    _UnderlineMetricTab(
                      label: '估算费用',
                      selected: _metric == UsageTrendMetric.cost,
                      onTap: () => _selectMetric(UsageTrendMetric.cost),
                    ),
                    _UnderlineMetricTab(
                      label: '调用事件',
                      selected: _metric == UsageTrendMetric.events,
                      onTap: () => _selectMetric(UsageTrendMetric.events),
                    ),
                    _UnderlineMetricTab(
                      label: '缓存命中率',
                      selected: _metric == UsageTrendMetric.hitRate,
                      onTap: () => _selectMetric(UsageTrendMetric.hitRate),
                    ),
                    _UnderlineMetricTab(
                      label: '生成速度',
                      selected: _metric == UsageTrendMetric.tps,
                      onTap: () => _selectMetric(UsageTrendMetric.tps),
                    ),
                    _UnderlineMetricTab(
                      label: '首字延时',
                      selected: _metric == UsageTrendMetric.ttft,
                      onTap: () => _selectMetric(UsageTrendMetric.ttft),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (agents.isNotEmpty) ...[
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final agent in agents)
                  Builder(
                    builder: (_) {
                      final hasFocus = _focusedAgents.isNotEmpty;
                      final focused = _focusedAgents.contains(agent);
                      final dimmed = hasFocus && !focused;
                      return MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: () => _toggleLegendAgent(agent),
                          child: AnimatedOpacity(
                            duration: const Duration(milliseconds: 140),
                            opacity: dimmed ? 0.36 : 1.0,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: focused
                                    ? c.surfaceSubtle
                                    : Colors.transparent,
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.xs),
                                border: focused
                                    ? Border.all(color: c.selectBorder)
                                    : null,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 8,
                                    height: 8,
                                    decoration: BoxDecoration(
                                      color: c.agentColor(agent),
                                      borderRadius: BorderRadius.circular(2.5),
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    agentDisplayName(agent),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: focused
                                          ? FontWeight.w600
                                          : FontWeight.w500,
                                      color: focused
                                          ? c.textPrimary
                                          : c.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          if (widget.expandHeight)
            Expanded(child: chartArea)
          else
            SizedBox(height: widget.height, child: chartArea),
        ],
      ),
    );
  }

  Widget _buildChart(
    QingyaPalette c, {
    required UsageTrendStyle style,
    required Color accent,
    required List<String> agents,
    required ({double total, double peak, double avg, int activeSlots}) stats,
  }) {
    final isStacked = style == UsageTrendStyle.stackedAgent ||
        style == UsageTrendStyle.stackedArea;

    final trackball = TrackballBehavior(
      enable: true,
      activationMode: ActivationMode.singleTap,
      lineType: TrackballLineType.vertical,
      lineDashArray: const [4, 3],
      lineWidth: 1.25,
      lineColor: accent.withValues(alpha: 0.55),
      tooltipDisplayMode: TrackballDisplayMode.groupAllPoints,
      tooltipAlignment: ChartAlignment.near,
      markerSettings: TrackballMarkerSettings(
        markerVisibility: TrackballVisibilityMode.visible,
        height: 9,
        width: 9,
        borderWidth: 2.2,
        color: c.card,
        borderColor: accent,
      ),
      builder: (BuildContext context, TrackballDetails details) {
        final idx = _resolveTrackballIndex(details);
        if (idx == null || idx < 0 || idx >= widget.points.length) {
          return const SizedBox.shrink();
        }
        return _TrackballTooltipCard(
          palette: c,
          point: widget.points[idx],
          metric: _metric,
          accent: accent,
          agents: isStacked ? agents : const [],
          formatValue: _formatVal,
        );
      },
    );

    final showAvgBand =
        !isStacked && stats.avg > 0 && stats.peak > stats.avg * 1.08;

    final disableAnim = !_animateNext || QingyaMotion.isReduced(context);
    final areaAnimMs = disableAnim ? 0.0 : 360.0;
    final barAnimMs = disableAnim ? 0.0 : 340.0;

    final List<CartesianSeries<UsageTrendPoint, String>> seriesList =
        switch (style) {
      UsageTrendStyle.area => [
          SplineAreaSeries<UsageTrendPoint, String>(
            name: '趋势',
            dataSource: widget.points,
            xValueMapper: (p, _) => p.label,
            yValueMapper: (p, _) => p.valueOf(_metric),
            splineType: SplineType.monotonic,
            borderColor: accent,
            borderWidth: 1.8,
            borderDrawMode: BorderDrawMode.top,
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0.0, 0.72, 1.0],
              colors: [
                accent.withValues(alpha: c.isDark ? 0.22 : 0.14),
                accent.withValues(alpha: c.isDark ? 0.05 : 0.03),
                accent.withValues(alpha: 0.0),
              ],
            ),
            markerSettings: const MarkerSettings(isVisible: false),
            animationDuration: areaAnimMs,
          ),
        ],
      UsageTrendStyle.bar => [
          ColumnSeries<UsageTrendPoint, String>(
            name: '柱状',
            dataSource: widget.points,
            xValueMapper: (p, _) => p.label,
            yValueMapper: (p, _) => p.valueOf(_metric),
            width: 0.56,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(3)),
            color: accent.withValues(alpha: c.isDark ? 0.88 : 0.85),
            animationDuration: barAnimMs,
          ),
        ],
      UsageTrendStyle.stackedArea => [
          for (final agent in agents)
            StackedAreaSeries<UsageTrendPoint, String>(
              name: agentDisplayName(agent),
              dataSource: widget.points,
              xValueMapper: (p, _) => p.label,
              yValueMapper: (p, _) => p.agentValueOf(agent, _metric),
              borderColor: c.agentColor(agent),
              borderWidth: 1.5,
              borderDrawMode: BorderDrawMode.top,
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  c.agentColor(agent).withValues(alpha: c.isDark ? 0.30 : 0.22),
                  c.agentColor(agent).withValues(alpha: 0.02),
                ],
              ),
              animationDuration: areaAnimMs,
            ),
        ],
      UsageTrendStyle.stackedAgent => [
          for (var i = 0; i < agents.length; i++)
            StackedColumnSeries<UsageTrendPoint, String>(
              name: agentDisplayName(agents[i]),
              dataSource: widget.points,
              xValueMapper: (p, _) => p.label,
              yValueMapper: (p, _) => p.agentValueOf(agents[i], _metric),
              width: 0.56,
              color: c.agentColor(agents[i]),
              borderRadius: i == agents.length - 1
                  ? const BorderRadius.vertical(top: Radius.circular(3))
                  : BorderRadius.zero,
              animationDuration: barAnimMs,
            ),
        ],
    };

    // 直接由 SfCartesianChart 原生处理鼠标悬停与离场，避免外层 MouseRegion
    // 把含 Y 轴宽度的外框坐标传入 plot 区域坐标系导致光标整体右偏。
    return SfCartesianChart(
      margin: const EdgeInsets.fromLTRB(2, 8, 8, 2),
      plotAreaBorderWidth: 0,
      trackballBehavior: trackball,
      // 常规 24h / 30 天等少桶视图关闭缩放手势以减少桌面滚动时的手势竞争，仅超长序列开启。
      zoomPanBehavior:
          (isWideLayout(context) && widget.points.length > 30) ? _zoomPan : null,
      primaryXAxis: CategoryAxis(
        majorGridLines: const MajorGridLines(width: 0),
        majorTickLines: const MajorTickLines(size: 0),
        axisLine: AxisLine(color: c.divider, width: 1),
        labelPlacement: style == UsageTrendStyle.area ||
                style == UsageTrendStyle.stackedArea
            ? LabelPlacement.onTicks
            : LabelPlacement.betweenTicks,
        edgeLabelPlacement: EdgeLabelPlacement.shift,
        labelIntersectAction: AxisLabelIntersectAction.hide,
        labelStyle: TextStyle(
          fontSize: 10,
          color: c.textTertiary,
          fontFeatures: kTabularFigures,
        ),
      ),
      primaryYAxis: NumericAxis(
        minimum: 0,
        maximum: _metric == UsageTrendMetric.hitRate ? 100 : null,
        desiredIntervals: 3,
        axisLine: const AxisLine(width: 0),
        majorTickLines: const MajorTickLines(size: 0),
        majorGridLines: MajorGridLines(
          color: c.divider,
          width: 1,
        ),
        axisLabelFormatter: (AxisLabelRenderDetails details) => ChartAxisLabel(
          _formatAxis(details.value.toDouble()),
          TextStyle(
            fontSize: 10,
            color: c.textTertiary,
            fontFeatures: kTabularFigures,
          ),
        ),
        plotBands: showAvgBand
            ? [
                PlotBand(
                  start: stats.avg,
                  end: stats.avg,
                  borderWidth: 1.1,
                  dashArray: const [5, 4],
                  borderColor: accent.withValues(alpha: 0.48),
                  text: '均值 ${_formatVal(stats.avg)}',
                  horizontalTextAlignment: TextAnchor.end,
                  verticalTextAlignment: TextAnchor.start,
                  textStyle: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    color: accent,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ]
            : const <PlotBand>[],
      ),
      series: seriesList,
    );
  }

  int? _resolveTrackballIndex(TrackballDetails details) {
    final indices = details.groupingModeInfo?.currentPointIndices;
    if (indices != null && indices.isNotEmpty) {
      return indices.first;
    }
    return details.pointIndex;
  }
}

class _UnderlineMetricTab extends StatelessWidget {
  const _UnderlineMetricTab({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      onTap: onTap,
      hoverColor: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.fromLTRB(2, 4, 2, 8),
        margin: const EdgeInsets.only(right: 18),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: selected ? c.textPrimary : Colors.transparent,
              width: 1.8,
            ),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? c.textPrimary : c.textTertiary,
          ),
        ),
      ),
    );
  }
}

class _ChartStyleIconToggle extends StatelessWidget {
  const _ChartStyleIconToggle({
    required this.value,
    required this.canStack,
    required this.onChanged,
  });

  final UsageTrendStyle value;
  final bool canStack;
  final ValueChanged<UsageTrendStyle> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final options = <(UsageTrendStyle, IconData, String)>[
      (UsageTrendStyle.area, Icons.show_chart_rounded, '曲线面积'),
      (UsageTrendStyle.bar, Icons.bar_chart_rounded, '柱状图'),
      if (canStack)
        (UsageTrendStyle.stackedAgent, Icons.stacked_bar_chart_rounded, '按渠道堆叠'),
    ];
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (style, icon, tip) in options)
            Tooltip(
              message: tip,
              child: InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.xs + 1),
                onTap: () {
                  if (style != value) onChanged(style);
                },
                child: AnimatedContainer(
                  duration: QingyaMotion.duration(context, QingyaMotion.fast),
                  width: 28,
                  height: 26,
                  decoration: BoxDecoration(
                    color: (value == style ||
                            (style == UsageTrendStyle.stackedAgent &&
                                value == UsageTrendStyle.stackedArea))
                        ? c.cardElevated
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(QingyaRadius.xs + 1),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    icon,
                    size: 14.5,
                    color: (value == style ||
                            (style == UsageTrendStyle.stackedAgent &&
                                value == UsageTrendStyle.stackedArea))
                        ? c.textPrimary
                        : c.textTertiary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TrackballTooltipCard extends StatelessWidget {
  const _TrackballTooltipCard({
    required this.palette,
    required this.point,
    required this.metric,
    required this.accent,
    required this.agents,
    required this.formatValue,
  });

  final QingyaPalette palette;
  final UsageTrendPoint point;
  final UsageTrendMetric metric;
  final Color accent;
  final List<String> agents;
  final String Function(double) formatValue;

  @override
  Widget build(BuildContext context) {
    final c = palette;
    final bg = c.isDark ? const Color(0xF022222A) : const Color(0xF51C1917);
    const fg = Color(0xFFF6F5F2);
    const sub = Color(0xB8F6F5F2);

    final activeAgents = <({String agent, double value})>[
      for (final a in agents)
        if (point.agentValueOf(a, metric) > 0)
          (agent: a, value: point.agentValueOf(a, metric)),
    ];

    return Container(
      constraints: const BoxConstraints(minWidth: 126, maxWidth: 210),
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.28),
            blurRadius: 14,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            point.title,
            style: const TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: sub,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: accent,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                formatValue(point.valueOf(metric)),
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w800,
                  color: fg,
                  fontFeatures: kTabularFigures,
                ),
              ),
              if (metric == UsageTrendMetric.tokens &&
                  point.metrics.estimatedCostUsd != null) ...[
                const SizedBox(width: 6),
                Text(
                  formatUsd(
                    point.metrics.estimatedCostUsd,
                    priced: point.metrics.priced,
                  ),
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: sub,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
              if (metric == UsageTrendMetric.tps &&
                  point.metrics.tpsCount > 0) ...[
                const SizedBox(width: 6),
                Text(
                  '${point.metrics.tpsCount} 次',
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: sub,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
              if (metric == UsageTrendMetric.ttft &&
                  point.metrics.ttftCount > 0) ...[
                const SizedBox(width: 6),
                Text(
                  '${point.metrics.ttftCount} 次',
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: sub,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ],
          ),
          if (activeAgents.isNotEmpty) ...[
            const SizedBox(height: 6),
            Container(height: 1, color: Colors.white.withValues(alpha: 0.1)),
            const SizedBox(height: 5),
            for (final item in activeAgents)
              Padding(
                padding: const EdgeInsets.only(bottom: 2.5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: c.agentColor(item.agent),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        agentDisplayName(item.agent),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 10.5, color: sub),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      formatValue(item.value),
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: fg,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _MiniPoint {
  const _MiniPoint(this.label, this.value);
  final String label;
  final double value;
}

/// 轻量迷你趋势曲线（Syncfusion 单调平滑面积 + 悬停十字游标，用于设备近 7 天、手机首屏与单会话曲线）。
class MiniTrendChart extends StatefulWidget {
  const MiniTrendChart({
    super.key,
    required this.labels,
    required this.values,
    required this.valueFormatter,
    this.color,
    this.height = 118,
  });

  final List<String> labels;
  final List<double> values;
  final String Function(double) valueFormatter;
  final Color? color;
  final double height;

  @override
  State<MiniTrendChart> createState() => _MiniTrendChartState();
}

class _MiniTrendChartState extends State<MiniTrendChart> {
  bool _animateNext = true;
  bool _disarmScheduled = false;
  String _lastSig = '';

  String _sig(List<String> labels, int len) {
    if (labels.isEmpty) return '$len';
    return '$len|${labels.first}|${labels.last}';
  }

  void _scheduleDisarm() {
    if (_disarmScheduled) return;
    _disarmScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _disarmScheduled = false;
      if (mounted) _animateNext = false;
    });
  }

  @override
  void initState() {
    super.initState();
    _lastSig = _sig(widget.labels, widget.values.length);
    _scheduleDisarm();
  }

  @override
  void didUpdateWidget(covariant MiniTrendChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextSig = _sig(widget.labels, widget.values.length);
    if (nextSig != _lastSig) {
      _lastSig = nextSig;
      _animateNext = true;
      _scheduleDisarm();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final accent = widget.color ?? c.primary;
    if (widget.values.isEmpty) {
      return SizedBox(
        height: widget.height,
        child: Center(
          child: Text(
            '暂无曲线数据',
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ),
      );
    }

    final pts = <_MiniPoint>[
      for (var i = 0; i < widget.values.length; i++)
        _MiniPoint(i < widget.labels.length ? widget.labels[i] : '$i',
            widget.values[i]),
    ];

    final trackball = TrackballBehavior(
      enable: true,
      activationMode: ActivationMode.singleTap,
      lineType: TrackballLineType.vertical,
      lineDashArray: const [3, 3],
      lineWidth: 1.1,
      lineColor: accent.withValues(alpha: 0.5),
      markerSettings: TrackballMarkerSettings(
        markerVisibility: TrackballVisibilityMode.visible,
        width: 7,
        height: 7,
        color: c.card,
        borderColor: accent,
        borderWidth: 2,
      ),
      builder: (BuildContext context, TrackballDetails details) {
        final idx = details.pointIndex;
        if (idx == null || idx < 0 || idx >= pts.length) {
          return const SizedBox.shrink();
        }
        final pt = pts[idx];
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            color: c.isDark ? const Color(0xF022222A) : const Color(0xF51C1917),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                pt.label,
                style: const TextStyle(
                  fontSize: 9.5,
                  color: Color(0xB8F6F5F2),
                  fontFeatures: kTabularFigures,
                ),
              ),
              Text(
                widget.valueFormatter(pt.value),
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFFF6F5F2),
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
        );
      },
    );

    final disableAnim = !_animateNext || QingyaMotion.isReduced(context);
    return SizedBox(
      height: widget.height,
      child: SfCartesianChart(
        margin: const EdgeInsets.fromLTRB(0, 6, 4, 0),
        plotAreaBorderWidth: 0,
        trackballBehavior: trackball,
        primaryXAxis: CategoryAxis(
          majorGridLines: const MajorGridLines(width: 0),
          majorTickLines: const MajorTickLines(size: 0),
          axisLine: AxisLine(color: c.divider, width: 1),
          labelPlacement: LabelPlacement.onTicks,
          edgeLabelPlacement: EdgeLabelPlacement.shift,
          labelIntersectAction: AxisLabelIntersectAction.hide,
          labelStyle: TextStyle(
            fontSize: 9.5,
            color: c.textTertiary,
            fontFeatures: kTabularFigures,
          ),
        ),
        primaryYAxis: NumericAxis(
          isVisible: false,
          minimum: 0,
          majorGridLines: MajorGridLines(
            color: c.divider,
            width: 1,
            dashArray: const [3, 3],
          ),
        ),
        series: <CartesianSeries<_MiniPoint, String>>[
          SplineAreaSeries<_MiniPoint, String>(
            dataSource: pts,
            xValueMapper: (p, _) => p.label,
            yValueMapper: (p, _) => p.value,
            splineType: SplineType.monotonic,
            borderColor: accent,
            borderWidth: 2.1,
            borderDrawMode: BorderDrawMode.top,
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                accent.withValues(alpha: c.isDark ? 0.30 : 0.22),
                accent.withValues(alpha: 0.0),
              ],
            ),
            markerSettings: MarkerSettings(
              isVisible: pts.length <= 10,
              width: 5,
              height: 5,
              color: c.card,
              borderColor: accent,
              borderWidth: 1.8,
            ),
            animationDuration: disableAnim ? 0 : 420,
          ),
        ],
      ),
    );
  }
}
