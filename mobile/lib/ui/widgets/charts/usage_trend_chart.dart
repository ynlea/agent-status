import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/dashboard_card.dart';

enum UsageTrendMetric { tokens, cost, events, hitRate, tps, ttft }

enum UsageTrendStyle { area, bar, stackedArea, stackedAgent }

/// 统一六大趋势指标的品牌低饱和色板，确保任意双指标叠加在六套主题下均互不撞色。
Color usageTrendMetricColor(QingyaPalette c, UsageTrendMetric metric) =>
    switch (metric) {
      UsageTrendMetric.tokens => c.primary,
      UsageTrendMetric.cost => c.agentClaude,
      UsageTrendMetric.hitRate => c.done,
      UsageTrendMetric.events => c.agentPi,
      UsageTrendMetric.ttft => c.working,
      UsageTrendMetric.tps => c.chartRose,
    };

String usageTrendMetricLabel(UsageTrendMetric metric) => switch (metric) {
      UsageTrendMetric.tokens => '总用量',
      UsageTrendMetric.cost => '估算费用',
      UsageTrendMetric.events => '调用次数',
      UsageTrendMetric.hitRate => '缓存命中',
      UsageTrendMetric.tps => '生成速度',
      UsageTrendMetric.ttft => '首字延时',
    };

String formatUsageTrendValue(UsageTrendMetric metric, double v) =>
    switch (metric) {
      UsageTrendMetric.tokens => formatTokens(v.round(), empty: '0'),
      UsageTrendMetric.cost => formatUsd(v),
      UsageTrendMetric.events => '${v.round()} 次',
      UsageTrendMetric.hitRate => '${v.toStringAsFixed(1)}%',
      UsageTrendMetric.tps => formatTps(v),
      UsageTrendMetric.ttft => formatTtftMs(v.round()),
    };

String formatUsageTrendAxis(UsageTrendMetric metric, double v) =>
    switch (metric) {
      UsageTrendMetric.tokens => formatAxisNumber(v),
      UsageTrendMetric.cost =>
        v <= 0 ? '\$0' : '\$${v.toStringAsFixed(v < 1 ? 2 : (v < 10 ? 1 : 0))}',
      UsageTrendMetric.events => formatAxisNumber(v),
      UsageTrendMetric.hitRate => '${v.round()}%',
      UsageTrendMetric.tps => v <= 0 ? '0' : '${v.round()}/s',
      UsageTrendMetric.ttft => v <= 0
          ? '0'
          : (v < 1000
              ? '${v.round()}ms'
              : '${(v / 1000).toStringAsFixed(v >= 10000 ? 0 : 1)}s'),
    };

class UsageTrendPoint {
  const UsageTrendPoint({
    required this.label,
    required this.title,
    required this.metrics,
    this.byAgent = const {},
    this.byStack = const {},
  });

  final String label;
  final String title;
  final UsageMetrics metrics;
  final Map<String, UsageMetrics> byAgent;

  /// 当前选中堆叠维度的明细（未显式传入时由调用方按维度决定是否回退到 byAgent）。
  final Map<String, UsageMetrics> byStack;

  static double metricValueOf(UsageMetrics m, UsageTrendMetric metric) =>
      switch (metric) {
        UsageTrendMetric.tokens => m.realUsage.toDouble(),
        UsageTrendMetric.cost => m.estimatedCostUsd ?? 0.0,
        UsageTrendMetric.events => m.eventCount.toDouble(),
        UsageTrendMetric.hitRate => ((m.cacheHitRate ?? 0.0) * 100.0),
        UsageTrendMetric.tps => m.avgTps ?? 0.0,
        UsageTrendMetric.ttft => (m.avgTtftMs ?? 0).toDouble(),
      };

  double valueOf(UsageTrendMetric metric) => metricValueOf(metrics, metric);

  double agentValueOf(String agent, UsageTrendMetric metric) {
    final m = byAgent[agent];
    return m == null ? 0 : metricValueOf(m, metric);
  }

  Map<String, UsageMetrics> stackMapFor(UsageTrendStackDimension dim) =>
      dim == UsageTrendStackDimension.agent
          ? (byStack.isNotEmpty ? byStack : byAgent)
          : byStack;
}

/// 将服务端返回的本地时区时间桶映射到前端槽位。
List<UsageTrendPoint> buildUsageTrendPoints({
  required UsageBreakdown? trend,
  required UsageBreakdown? agentTrend,
  required bool byHour,
  required bool bucketed,
  required List<DateTime> slots,
  UsageBreakdown? stackTrend,
  UsageTrendStackDimension stackDimension = UsageTrendStackDimension.agent,
}) {
  final raw = trend?.groups ?? const <UsageBreakdownGroup>[];
  final byKey = <String, UsageMetrics>{for (final g in raw) g.key: g.metrics};

  Map<String, Map<String, UsageMetrics>> indexStacked(
    UsageBreakdown? bd, {
    required bool lowercaseItem,
  }) {
    final out = <String, Map<String, UsageMetrics>>{};
    for (final g in bd?.groups ?? const <UsageBreakdownGroup>[]) {
      final sep = g.key.indexOf('|');
      if (sep <= 0 || sep >= g.key.length - 1) continue;
      final bucket = g.key.substring(0, sep);
      final rawItem = g.key.substring(sep + 1);
      final item = lowercaseItem ? rawItem.toLowerCase() : rawItem;
      (out[bucket] ??= <String, UsageMetrics>{})[item] = g.metrics;
    }
    return out;
  }

  final agentByKey = indexStacked(agentTrend, lowercaseItem: true);
  final stackByKey = stackDimension == UsageTrendStackDimension.agent
      ? (stackTrend != null
          ? indexStacked(stackTrend, lowercaseItem: true)
          : agentByKey)
      : indexStacked(stackTrend, lowercaseItem: false);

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

  Map<String, UsageMetrics> lookupStacks(DateTime slot) {
    final key = byHour ? localHourKey(slot) : localDayKey(slot);
    return stackByKey[key] ?? const {};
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
      final stackBuckets = <String, List<UsageMetrics>>{};
      var day = bStart;
      while (day.isBefore(bEnd)) {
        final m = lookupSlot(day);
        if (m.realUsage > 0 || m.eventCount > 0) list.add(m);
        for (final entry in lookupAgents(day).entries) {
          (agentBuckets[entry.key] ??= <UsageMetrics>[]).add(entry.value);
        }
        if (stackDimension != UsageTrendStackDimension.agent) {
          for (final entry in lookupStacks(day).entries) {
            (stackBuckets[entry.key] ??= <UsageMetrics>[]).add(entry.value);
          }
        }
        day = day.add(const Duration(days: 1));
      }
      final summedAgents = {
        for (final e in agentBuckets.entries) e.key: sumMetrics(e.value),
      };
      final summedStacks = stackDimension == UsageTrendStackDimension.agent
          ? summedAgents
          : {
              for (final e in stackBuckets.entries) e.key: sumMetrics(e.value),
            };
      final endLabel = bEnd.subtract(const Duration(days: 1));
      out.add(
        UsageTrendPoint(
          label: '${bStart.month}/${bStart.day}',
          title: '${localDayKey(bStart)} ~ ${localDayKey(endLabel)}',
          metrics: sumMetrics(list),
          byAgent: summedAgents,
          byStack: summedStacks,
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
        byStack: lookupStacks(slot),
      ),
  ];
}

const _kStackOtherKey = '__other__';

/// 单条堆叠系列（已按 Top 5 +「其他」聚合，供图例、绘制器与悬停浮层共用）。
class UsageTrendStackSeries {
  const UsageTrendStackSeries({
    required this.key,
    required this.label,
    required this.color,
    required this.values,
    this.tooltipLabel,
    this.isOther = false,
  });

  final String key;
  final String label;
  final String? tooltipLabel;
  final Color color;
  final List<double> values;
  final bool isOther;

  double valueAt(int idx) => idx >= 0 && idx < values.length ? values[idx] : 0;
}

({String name, String? host}) _splitProjectStackKey(String raw) {
  final parts = raw.split('\x1f');
  final host = parts.length > 1 && parts.first.trim().isNotEmpty
      ? parts.first.trim()
      : null;
  final rawPath = parts.length > 1 ? parts[1].trim() : raw.trim();
  if (rawPath.isEmpty || rawPath == '未知项目') {
    return (name: '未知项目', host: host);
  }
  final segs = rawPath
      .replaceAll('\\', '/')
      .split('/')
      .where((e) => e.isNotEmpty)
      .toList();
  return (name: segs.isEmpty ? rawPath : segs.last, host: host);
}

List<Color> _stackPaletteForDim(QingyaPalette c) => [
      c.primary,
      c.agentClaude,
      c.done,
      c.agentPi,
      c.working,
      c.chartRose,
    ];

Color _stackOtherColor(QingyaPalette c) =>
    c.isDark ? const Color(0xFF6B7280) : const Color(0xFF9CA3AF);

/// 轻芽自研纯矢量 CustomPaint 交互式趋势图（支持双纵轴多指标叠加）：
/// - 与活跃日历、工作节律共享发丝虚线网格、峰值金花锚点、毛玻璃磁吸读数与三套主题色板
/// - 支持平滑曲线 / 质感柱状 / 按渠道堆叠 3 种主力形态，且支持左主轴 + 右辅轴双指标同图对比
/// - 同时间窗实时增量刷新原地静默更新零重播，切换时间窗或指标时曲线丝滑原地变形
class UsageTrendChartCard extends StatefulWidget {
  const UsageTrendChartCard({
    super.key,
    required this.points,
    required this.title,
    this.subtitle,
    this.height = 230,
    this.allowControls = true,
    this.showMetricTabs = true,
    this.showDualControls = false,
    this.expandHeight = false,
    this.initialStyle = UsageTrendStyle.area,
    this.initialMetric = UsageTrendMetric.tokens,
    this.metric,
    this.onMetricChanged,
    this.secondaryMetric,
    this.onSecondaryMetricChanged,
    this.enableStackDimensions = false,
    this.stackDimension = UsageTrendStackDimension.agent,
    this.stackLoading = false,
    this.onStackDimensionChanged,
    this.onStyleChanged,
  });

  final List<UsageTrendPoint> points;
  final String title;
  final String? subtitle;
  final double height;
  final bool allowControls;

  /// 是否显示内部指标切换栏（当由外部联动指标卡控制时可关闭以去重）。
  final bool showMetricTabs;

  /// 是否显示双指标图例与快捷叠加组合栏（用量页开启，首页保持清爽单图）。
  final bool showDualControls;
  final bool expandHeight;
  final UsageTrendStyle initialStyle;
  final UsageTrendMetric initialMetric;

  /// 受控左主轴指标：传入后随外部选中指标卡实时切换。
  final UsageTrendMetric? metric;
  final ValueChanged<UsageTrendMetric>? onMetricChanged;

  /// 可选右辅轴叠加指标（设为 null 时仅展示单指标）。
  final UsageTrendMetric? secondaryMetric;
  final ValueChanged<UsageTrendMetric?>? onSecondaryMetricChanged;

  /// 是否启用四维堆叠切换栏（用量页开启：按渠道 / 按模型 / 按项目 / 按设备）。
  final bool enableStackDimensions;
  final UsageTrendStackDimension stackDimension;
  final bool stackLoading;
  final ValueChanged<UsageTrendStackDimension>? onStackDimensionChanged;
  final ValueChanged<UsageTrendStyle>? onStyleChanged;

  @override
  State<UsageTrendChartCard> createState() => _UsageTrendChartCardState();
}

class _UsageTrendChartCardState extends State<UsageTrendChartCard> {
  late UsageTrendStyle _style;
  late UsageTrendMetric _metric;
  UsageTrendMetric? _secondaryMetric;
  final Set<String> _focusedStackKeys = <String>{};
  bool _animateNext = true;
  bool _disarmScheduled = false;
  String _lastSlotSignature = '';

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
    _secondaryMetric = widget.secondaryMetric;
    _lastSlotSignature = _slotSignature(widget.points);
    _scheduleDisarm();
  }

  @override
  void didUpdateWidget(covariant UsageTrendChartCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextSig = _slotSignature(widget.points);
    final metricChanged = widget.metric != null && widget.metric != _metric;
    final secondaryChanged =
        widget.secondaryMetric != oldWidget.secondaryMetric;
    final dimChanged = widget.stackDimension != oldWidget.stackDimension;
    final stackLoaded = oldWidget.stackLoading && !widget.stackLoading;
    if (metricChanged) {
      _metric = widget.metric!;
      _armAnimation();
    }
    if (secondaryChanged) {
      _secondaryMetric = widget.secondaryMetric;
      _armAnimation();
    }
    if (dimChanged) {
      _focusedStackKeys.clear();
      _armAnimation();
    } else if (stackLoaded) {
      _armAnimation();
    }
    if (!metricChanged &&
        !secondaryChanged &&
        !dimChanged &&
        !stackLoaded &&
        nextSig != _lastSlotSignature) {
      // 仅在切换时间范围/槽位结构时播放入场变形动画，同时间窗的静默增量刷新原地更新不重播。
      _lastSlotSignature = nextSig;
      _armAnimation();
    } else if (nextSig != _lastSlotSignature) {
      _lastSlotSignature = nextSig;
    }
  }

  void _selectMetric(UsageTrendMetric next) {
    if (next == _metric) return;
    _armAnimation();
    setState(() {
      if (_secondaryMetric == next) {
        _secondaryMetric = _metric;
      }
      _metric = next;
    });
    widget.onMetricChanged?.call(next);
    if (widget.onSecondaryMetricChanged != null &&
        widget.secondaryMetric == next) {
      widget.onSecondaryMetricChanged!(_secondaryMetric);
    }
  }

  void _selectSecondary(UsageTrendMetric? next) {
    final normalized = next == _metric ? null : next;
    if (normalized == _secondaryMetric) return;
    _armAnimation();
    setState(() => _secondaryMetric = normalized);
    widget.onSecondaryMetricChanged?.call(normalized);
  }

  void _applyCombo(UsageTrendMetric primary, UsageTrendMetric? secondary) {
    final normalizedSecondary = secondary == primary ? null : secondary;
    final styleChanged = _style == UsageTrendStyle.stackedAgent ||
        _style == UsageTrendStyle.stackedArea;
    if (!styleChanged &&
        primary == _metric &&
        normalizedSecondary == _secondaryMetric) {
      return;
    }
    _armAnimation();
    setState(() {
      if (styleChanged) _style = UsageTrendStyle.area;
      _metric = primary;
      _secondaryMetric = normalizedSecondary;
    });
    widget.onMetricChanged?.call(primary);
    widget.onSecondaryMetricChanged?.call(normalizedSecondary);
    if (styleChanged) {
      widget.onStyleChanged?.call(UsageTrendStyle.area);
    }
  }

  void _toggleLegendKey(String key) {
    _armAnimation();
    setState(() {
      if (_focusedStackKeys.contains(key)) {
        _focusedStackKeys.remove(key);
      } else {
        _focusedStackKeys.add(key);
      }
    });
  }

  bool get _hasStackData => widget.points.any(
        (p) => p
            .stackMapFor(widget.stackDimension)
            .values
            .any((m) => m.realUsage > 0 || m.eventCount > 0),
      );

  bool get _hasAnyPointVolume => widget.points
      .any((p) => p.metrics.realUsage > 0 || p.metrics.eventCount > 0);

  List<UsageTrendStackSeries> _buildStackSeries(QingyaPalette c) {
    final dim = widget.stackDimension;
    final metricTotals = <String, double>{};
    final usageTotals = <String, double>{};
    for (final p in widget.points) {
      for (final e in p.stackMapFor(dim).entries) {
        final mv = UsageTrendPoint.metricValueOf(e.value, _metric);
        final uv = e.value.realUsage.toDouble();
        if (mv > 0 || uv > 0 || e.value.eventCount > 0) {
          metricTotals[e.key] = (metricTotals[e.key] ?? 0) + mv;
          usageTotals[e.key] = (usageTotals[e.key] ?? 0) + uv;
        }
      }
    }
    if (metricTotals.isEmpty) return const [];

    final orderedKeys = metricTotals.keys.toList()
      ..sort((a, b) {
        final cmp = (metricTotals[b] ?? 0).compareTo(metricTotals[a] ?? 0);
        if (cmp != 0) return cmp;
        final uCmp = (usageTotals[b] ?? 0).compareTo(usageTotals[a] ?? 0);
        if (uCmp != 0) return uCmp;
        return a.compareTo(b);
      });

    // Top 5 独立着色，其余归并到中性灰「其他」，保持堆叠视觉清晰不杂乱。
    const topLimit = 5;
    final topKeys = orderedKeys.take(topLimit).toList();
    final otherKeys = orderedKeys.length > topLimit
        ? orderedKeys.sublist(topLimit)
        : const <String>[];

    // 项目维度若 Top 5 出现同名目录（跨设备同名仓库），自动附加设备名消歧。
    final projectNameCounts = <String, int>{};
    if (dim == UsageTrendStackDimension.project) {
      for (final k in topKeys) {
        final parsed = _splitProjectStackKey(k);
        projectNameCounts[parsed.name] =
            (projectNameCounts[parsed.name] ?? 0) + 1;
      }
    }

    final palette = _stackPaletteForDim(c);
    final specs = <UsageTrendStackSeries>[];
    for (var i = 0; i < topKeys.length; i++) {
      final key = topKeys[i];
      String label;
      String? tooltipLabel;
      switch (dim) {
        case UsageTrendStackDimension.agent:
          label = agentDisplayName(key);
        case UsageTrendStackDimension.model:
          label = key.trim().isEmpty ? '未知模型' : key.trim();
          tooltipLabel = label;
        case UsageTrendStackDimension.project:
          final parsed = _splitProjectStackKey(key);
          final dup = (projectNameCounts[parsed.name] ?? 0) > 1;
          label = dup && parsed.host != null
              ? '${parsed.name} · ${parsed.host}'
              : parsed.name;
          final parts = key.split('\x1f');
          tooltipLabel = parts.length > 1
              ? '${parts[1]} (${parts.first})'
              : key;
        case UsageTrendStackDimension.machine:
          label = key.trim().isEmpty ? '未知设备' : key.trim();
          tooltipLabel = label;
      }
      final color = dim == UsageTrendStackDimension.agent
          ? c.agentColor(key)
          : palette[i % palette.length];
      final values = <double>[
        for (final p in widget.points)
          () {
            final m = p.stackMapFor(dim)[key];
            return m == null ? 0.0 : UsageTrendPoint.metricValueOf(m, _metric);
          }(),
      ];
      specs.add(
        UsageTrendStackSeries(
          key: key,
          label: label,
          tooltipLabel: tooltipLabel,
          color: color,
          values: values,
        ),
      );
    }

    if (otherKeys.isNotEmpty) {
      final otherValues = <double>[
        for (final p in widget.points)
          otherKeys.fold<double>(0.0, (sum, k) {
            final m = p.stackMapFor(dim)[k];
            return sum +
                (m == null ? 0.0 : UsageTrendPoint.metricValueOf(m, _metric));
          }),
      ];
      if (otherValues.any((v) => v > 0)) {
        specs.add(
          UsageTrendStackSeries(
            key: _kStackOtherKey,
            label: '其他',
            tooltipLabel: '其余 ${otherKeys.length} 项合并',
            color: _stackOtherColor(c),
            values: otherValues,
            isOther: true,
          ),
        );
      }
    }
    return specs;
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
    final isAdditiveMetric = _metric != UsageTrendMetric.hitRate &&
        _metric != UsageTrendMetric.tps &&
        _metric != UsageTrendMetric.ttft;
    final canStack = isAdditiveMetric &&
        (widget.enableStackDimensions
            ? (_hasStackData || widget.stackLoading || _hasAnyPointVolume)
            : _hasStackData);
    final effectiveStyle =
        ((_style == UsageTrendStyle.stackedAgent ||
                    _style == UsageTrendStyle.stackedArea) &&
                !canStack)
            ? UsageTrendStyle.area
            : _style;

    final isStacked = effectiveStyle == UsageTrendStyle.stackedAgent ||
        effectiveStyle == UsageTrendStyle.stackedArea;
    final effectiveSecondary =
        (!isStacked && _secondaryMetric != null && _secondaryMetric != _metric)
            ? _secondaryMetric
            : null;
    final stackSeries =
        isStacked ? _buildStackSeries(c) : const <UsageTrendStackSeries>[];
    final activeStackSeries = _focusedStackKeys.isEmpty
        ? stackSeries
        : stackSeries.where((s) => _focusedStackKeys.contains(s.key)).toList();
    final chartStackSeries =
        activeStackSeries.isEmpty ? stackSeries : activeStackSeries;
    final stats = _computeStats();
    final accent = usageTrendMetricColor(c, _metric);
    final secondaryAccent = effectiveSecondary == null
        ? null
        : usageTrendMetricColor(c, effectiveSecondary);

    final disableAnim = !_animateNext || QingyaMotion.isReduced(context);
    final animMs = disableAnim ? 0 : 360;

    final Widget chartArea;
    if (widget.points.isEmpty) {
      chartArea = Center(
        child: Text(
          '暂无趋势数据',
          style: TextStyle(fontSize: 12, color: c.textTertiary),
        ),
      );
    } else if (isStacked && !widget.stackLoading && stackSeries.isEmpty) {
      chartArea = Center(
        child: Text(
          '当前时间窗暂无${widget.stackDimension.label}堆叠数据',
          style: TextStyle(fontSize: 12, color: c.textTertiary),
        ),
      );
    } else {
      chartArea = AnimatedOpacity(
        duration: const Duration(milliseconds: 160),
        opacity: isStacked && widget.stackLoading ? 0.52 : 1.0,
        child: QingyaTrendCanvas(
          points: widget.points,
          metric: _metric,
          secondaryMetric: effectiveSecondary,
          style: effectiveStyle,
          accent: accent,
          secondaryAccent: secondaryAccent,
          stackSeries: chartStackSeries,
          avgValue: stats.avg,
          peakValue: stats.peak,
          animationDurationMs: animMs,
        ),
      );
    }

    final wide = isWideLayout(context);
    final peakAvgText =
        '峰值 ${formatUsageTrendValue(_metric, stats.peak)} · 均值 ${formatUsageTrendValue(_metric, stats.avg)}';
    final styleToggle = _ChartStyleIconToggle(
      value: effectiveStyle,
      canStack: canStack,
      multiDimStack: widget.enableStackDimensions,
      onChanged: (v) {
        _armAnimation();
        setState(() => _style = v);
        widget.onStyleChanged?.call(v);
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
          // 双纵轴图例与快捷双指标组合条（仅在非渠道堆叠时展示）
          if (widget.allowControls &&
              widget.showDualControls &&
              !isStacked &&
              widget.points.isNotEmpty) ...[
            _DualMetricToolbar(
              primary: _metric,
              secondary: effectiveSecondary,
              primaryColor: accent,
              secondaryColor: secondaryAccent,
              wide: wide,
              onClearSecondary: () => _selectSecondary(null),
              onApplyCombo: _applyCombo,
            ),
            const SizedBox(height: 8),
          ],
          // 堆叠维度切换条（与双纵轴工具条互斥，仅在堆叠模式下展示）
          if (widget.allowControls &&
              widget.enableStackDimensions &&
              isStacked &&
              widget.points.isNotEmpty) ...[
            _StackDimensionToolbar(
              value: widget.stackDimension,
              loading: widget.stackLoading,
              onChanged: (dim) {
                if (dim == widget.stackDimension) return;
                _focusedStackKeys.clear();
                _armAnimation();
                widget.onStackDimensionChanged?.call(dim);
              },
            ),
            const SizedBox(height: 8),
          ],
          if (stackSeries.isNotEmpty) ...[
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final item in stackSeries)
                  Builder(
                    builder: (_) {
                      final hasFocus = _focusedStackKeys.isNotEmpty;
                      final focused = _focusedStackKeys.contains(item.key);
                      final dimmed = hasFocus && !focused;
                      final pill = MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: () => _toggleLegendKey(item.key),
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
                                      color: item.color,
                                      borderRadius: BorderRadius.circular(2.5),
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 164,
                                    ),
                                    child: Text(
                                      item.label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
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
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                      if (item.tooltipLabel != null &&
                          item.tooltipLabel != item.label) {
                        return Tooltip(
                          message: item.tooltipLabel!,
                          child: pill,
                        );
                      }
                      return pill;
                    },
                  ),
                if (_focusedStackKeys.isNotEmpty)
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: () {
                        _armAnimation();
                        setState(_focusedStackKeys.clear);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        child: Text(
                          '重置',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                    ),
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
}

/// 极简双纵轴图例与按需对比菜单（去边框降噪，仅保留线条色标与轻量下拉）。
class _DualMetricToolbar extends StatelessWidget {
  const _DualMetricToolbar({
    required this.primary,
    required this.secondary,
    required this.primaryColor,
    required this.secondaryColor,
    required this.wide,
    required this.onClearSecondary,
    required this.onApplyCombo,
  });

  final UsageTrendMetric primary;
  final UsageTrendMetric? secondary;
  final Color primaryColor;
  final Color? secondaryColor;
  final bool wide;
  final VoidCallback onClearSecondary;
  final void Function(UsageTrendMetric primary, UsageTrendMetric? secondary)
      onApplyCombo;

  static const _presets = <(String, UsageTrendMetric, UsageTrendMetric?)>[
    ('用量 × 命中', UsageTrendMetric.tokens, UsageTrendMetric.hitRate),
    ('用量 × 费用', UsageTrendMetric.tokens, UsageTrendMetric.cost),
    ('次数 × 首字', UsageTrendMetric.events, UsageTrendMetric.ttft),
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

    final legendRow = Wrap(
      spacing: 12,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _InlineAxisLegend(
          label: '左轴 · ${usageTrendMetricLabel(primary)}',
          color: primaryColor,
          dashed: false,
        ),
        if (secondary != null && secondaryColor != null)
          _InlineAxisLegend(
            label: '右轴 · ${usageTrendMetricLabel(secondary!)}',
            color: secondaryColor!,
            dashed: true,
            onRemove: onClearSecondary,
          ),
      ],
    );

    final compareMenu = PopupMenuButton<(UsageTrendMetric, UsageTrendMetric?)>(
      tooltip: '叠加或切换对比指标',
      padding: EdgeInsets.zero,
      color: c.cardElevated,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(QingyaRadius.sm + 2),
        side: BorderSide(color: c.hairline),
      ),
      onSelected: (pair) => onApplyCombo(pair.$1, pair.$2),
      itemBuilder: (context) {
        final items = <PopupMenuEntry<(UsageTrendMetric, UsageTrendMetric?)>>[];
        for (final (label, p, s) in _presets) {
          final isCur = primary == p && secondary == s;
          items.add(
            PopupMenuItem(
              height: 34,
              value: (p, s),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: isCur ? FontWeight.w600 : FontWeight.w500,
                        color: isCur ? c.primary : c.textPrimary,
                      ),
                    ),
                  ),
                  if (isCur)
                    Icon(Icons.check_rounded, size: 14, color: c.primary),
                ],
              ),
            ),
          );
        }
        items.add(const PopupMenuDivider(height: 8));
        for (final m in UsageTrendMetric.values) {
          if (m == primary) continue;
          final isCur = secondary == m;
          items.add(
            PopupMenuItem(
              height: 32,
              value: (primary, m),
              child: Row(
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: usageTrendMetricColor(c, m),
                        width: 1.5,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '叠加 ${usageTrendMetricLabel(m)}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: isCur ? FontWeight.w600 : FontWeight.w400,
                        color: isCur ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                  ),
                  if (isCur)
                    Icon(Icons.check_rounded, size: 14, color: c.primary),
                ],
              ),
            ),
          );
        }
        if (secondary != null) {
          items.add(const PopupMenuDivider(height: 8));
          items.add(
            PopupMenuItem(
              height: 32,
              value: (primary, null),
              child: Text(
                '仅单指标',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
          );
        }
        return items;
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.65 : 0.72),
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              secondary == null
                  ? Icons.add_rounded
                  : Icons.compare_arrows_rounded,
              size: 13,
              color: c.textSecondary,
            ),
            const SizedBox(width: 4),
            Text(
              secondary == null ? '叠加对比' : '切换对比',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 14,
              color: c.textTertiary,
            ),
          ],
        ),
      ),
    );

    return Row(
      children: [
        Expanded(child: legendRow),
        const SizedBox(width: 8),
        compareMenu,
      ],
    );
  }
}

class _InlineAxisLegend extends StatelessWidget {
  const _InlineAxisLegend({
    required this.label,
    required this.color,
    required this.dashed,
    this.onRemove,
  });

  final String label;
  final Color color;
  final bool dashed;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 14,
          height: 6,
          child: CustomPaint(
            painter: _LegendSwatchPainter(color: color, dashed: dashed),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
            color: dashed ? c.textSecondary : c.textPrimary,
          ),
        ),
        if (onRemove != null) ...[
          const SizedBox(width: 2),
          InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            onTap: onRemove,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(
                Icons.close_rounded,
                size: 12.5,
                color: c.textTertiary,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _LegendSwatchPainter extends CustomPainter {
  const _LegendSwatchPainter({required this.color, required this.dashed});

  final Color color;
  final bool dashed;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    if (!dashed) {
      canvas.drawLine(Offset(1, cy), Offset(size.width - 1, cy), paint);
    } else {
      canvas.drawLine(Offset(1, cy), Offset(5, cy), paint);
      canvas.drawLine(Offset(8.5, cy), Offset(size.width - 1, cy), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _LegendSwatchPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.dashed != dashed;
}

/// 堆叠维度分段栏（按渠道 / 按模型 / 按项目 / 按设备），仅在堆叠模式下展示。
class _StackDimensionToolbar extends StatelessWidget {
  const _StackDimensionToolbar({
    required this.value,
    required this.loading,
    required this.onChanged,
  });

  final UsageTrendStackDimension value;
  final bool loading;
  final ValueChanged<UsageTrendStackDimension> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      children: [
        Flexible(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Container(
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final dim in UsageTrendStackDimension.values)
                    InkWell(
                      borderRadius: BorderRadius.circular(QingyaRadius.xs + 1),
                      onTap: () => onChanged(dim),
                      child: AnimatedContainer(
                        duration:
                            QingyaMotion.duration(context, QingyaMotion.fast),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: dim == value
                              ? c.cardElevated
                              : Colors.transparent,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.xs + 1),
                        ),
                        child: Text(
                          dim.label,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: dim == value
                                ? FontWeight.w600
                                : FontWeight.w500,
                            color:
                                dim == value ? c.textPrimary : c.textSecondary,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        if (loading) ...[
          const SizedBox(width: 10),
          SizedBox(
            width: 11,
            height: 11,
            child: CircularProgressIndicator(
              strokeWidth: 1.6,
              color: c.textTertiary,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            '加载中',
            style: TextStyle(fontSize: 11, color: c.textTertiary),
          ),
        ],
      ],
    );
  }
}

/// 纯矢量轻芽趋势画布（对外暴露 `animationDurationMs` 与 `Key('usage_trend_plot_area')` 便于精准测试）。
class QingyaTrendCanvas extends StatefulWidget {
  const QingyaTrendCanvas({
    super.key,
    required this.points,
    required this.metric,
    required this.style,
    required this.accent,
    required this.stackSeries,
    required this.avgValue,
    required this.peakValue,
    required this.animationDurationMs,
    this.secondaryMetric,
    this.secondaryAccent,
  });

  final List<UsageTrendPoint> points;
  final UsageTrendMetric metric;
  final UsageTrendMetric? secondaryMetric;
  final UsageTrendStyle style;
  final Color accent;
  final Color? secondaryAccent;
  final List<UsageTrendStackSeries> stackSeries;
  final double avgValue;
  final double peakValue;
  final int animationDurationMs;

  @override
  State<QingyaTrendCanvas> createState() => _QingyaTrendCanvasState();
}

class _QingyaTrendCanvasState extends State<QingyaTrendCanvas>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animCtrl;
  final ValueNotifier<int?> _hoveredIdx = ValueNotifier<int?>(null);
  late final Listenable _repaint = Listenable.merge([_animCtrl, _hoveredIdx]);

  List<double> _fromNormP = const [];
  List<double> _toNormP = const [];
  List<double> _fromNormS = const [];
  List<double> _toNormS = const [];
  double _pCeiling = 1.0;
  double _sCeiling = 100.0;

  bool get _hasSecondary =>
      widget.secondaryMetric != null &&
      widget.style != UsageTrendStyle.stackedAgent &&
      widget.style != UsageTrendStyle.stackedArea;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: Duration(
        milliseconds: math.max(1, widget.animationDurationMs),
      ),
    );
    _syncSeries(initial: true);
  }

  @override
  void didUpdateWidget(covariant QingyaTrendCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_hoveredIdx.value != null &&
        _hoveredIdx.value! >= widget.points.length) {
      _hoveredIdx.value = null;
    }
    _syncSeries(initial: false);
  }

  @override
  void dispose() {
    _animCtrl.dispose();
    _hoveredIdx.dispose();
    super.dispose();
  }

  double _metricCeiling(UsageTrendMetric metric, List<double> values) {
    if (metric == UsageTrendMetric.hitRate) return 100.0;
    final maxV = values.isEmpty ? 0.0 : values.reduce(math.max);
    return _niceAxisCeiling(maxV);
  }

  void _syncSeries({required bool initial}) {
    final pts = widget.points;
    final isStacked = widget.style == UsageTrendStyle.stackedAgent ||
        widget.style == UsageTrendStyle.stackedArea;

    final pValues = isStacked
        ? [
            for (var i = 0; i < pts.length; i++)
              widget.stackSeries.fold<double>(
                0.0,
                (sum, s) => sum + s.valueAt(i),
              ),
          ]
        : [for (final p in pts) p.valueOf(widget.metric)];

    final pCeil = _metricCeiling(widget.metric, pValues);
    final nextNormP = [
      for (final v in pValues) (v / pCeil).clamp(0.0, 1.0),
    ];

    double sCeil = 100.0;
    List<double> nextNormS = const [];
    if (_hasSecondary) {
      final sm = widget.secondaryMetric!;
      final sValues = [for (final p in pts) p.valueOf(sm)];
      sCeil = _metricCeiling(sm, sValues);
      nextNormS = [
        for (final v in sValues) (v / sCeil).clamp(0.0, 1.0),
      ];
    }

    final tNow = Curves.easeOutCubic.transform(_animCtrl.value);
    List<double> snapshotCurrent(List<double> from, List<double> to) {
      if (to.isEmpty) return const [];
      if (from.length != to.length) return to;
      return [
        for (var i = 0; i < to.length; i++) from[i] + (to[i] - from[i]) * tNow,
      ];
    }

    final prevP = initial
        ? List<double>.filled(nextNormP.length, 0.0)
        : snapshotCurrent(_fromNormP, _toNormP);
    final prevS = initial
        ? List<double>.filled(nextNormS.length, 0.0)
        : snapshotCurrent(_fromNormS, _toNormS);

    _pCeiling = pCeil;
    _sCeiling = sCeil;
    _fromNormP = prevP.length == nextNormP.length
        ? prevP
        : List<double>.filled(nextNormP.length, 0.0);
    _toNormP = nextNormP;
    _fromNormS = prevS.length == nextNormS.length
        ? prevS
        : List<double>.filled(nextNormS.length, 0.0);
    _toNormS = nextNormS;

    if (widget.animationDurationMs <= 0) {
      _fromNormP = _toNormP;
      _fromNormS = _toNormS;
      _animCtrl.stop();
      _animCtrl.value = 1.0;
    } else {
      _animCtrl.duration = Duration(milliseconds: widget.animationDurationMs);
      _animCtrl.forward(from: 0.0);
    }
  }

  _TrendChartLayout _layoutFor(Size size) {
    final padL = 46.0;
    final padR = _hasSecondary ? 46.0 : 12.0;
    const padT = 24.0;
    const padB = 24.0;
    final plotW = math.max(1.0, size.width - padL - padR);
    final plotH = math.max(1.0, size.height - padT - padB);
    return _TrendChartLayout(
      size: size,
      plotRect: Rect.fromLTWH(padL, padT, plotW, plotH),
      centeredSlots: widget.style == UsageTrendStyle.bar ||
          widget.style == UsageTrendStyle.stackedAgent,
      count: widget.points.length,
    );
  }

  void _updatePointer(Offset localPos, _TrendChartLayout layout) {
    if (widget.points.isEmpty) return;
    final r = layout.plotRect;
    // 允许轻微贴边命中（±8px），移出上下边界外则隐藏浮层
    if (localPos.dx < r.left - 8 ||
        localPos.dx > r.right + 8 ||
        localPos.dy < r.top - 14 ||
        localPos.dy > r.bottom + 14) {
      if (_hoveredIdx.value != null) _hoveredIdx.value = null;
      return;
    }
    final idx = layout.indexAtX(localPos.dx);
    if (_hoveredIdx.value != idx) {
      _hoveredIdx.value = idx;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final isStacked = widget.style == UsageTrendStyle.stackedAgent ||
        widget.style == UsageTrendStyle.stackedArea;

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(
          constraints.maxWidth.isFinite ? constraints.maxWidth : 320,
          constraints.maxHeight.isFinite ? constraints.maxHeight : 220,
        );
        final layout = _layoutFor(size);

        return MouseRegion(
          cursor: SystemMouseCursors.precise,
          onHover: (e) => _updatePointer(e.localPosition, layout),
          onExit: (_) => _hoveredIdx.value = null,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _updatePointer(d.localPosition, layout),
            onHorizontalDragStart: (d) =>
                _updatePointer(d.localPosition, layout),
            onHorizontalDragUpdate: (d) =>
                _updatePointer(d.localPosition, layout),
            onHorizontalDragEnd: (_) => _hoveredIdx.value = null,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(
                  child: CustomPaint(
                    painter: _QingyaTrendPainter(
                      palette: c,
                      layout: layout,
                      points: widget.points,
                      metric: widget.metric,
                      secondaryMetric:
                          _hasSecondary ? widget.secondaryMetric : null,
                      style: widget.style,
                      accent: widget.accent,
                      secondaryAccent: widget.secondaryAccent,
                      stackSeries: widget.stackSeries,
                      fromNormP: _fromNormP,
                      toNormP: _toNormP,
                      fromNormS: _fromNormS,
                      toNormS: _toNormS,
                      pCeiling: _pCeiling,
                      sCeiling: _sCeiling,
                      avgValue: widget.avgValue,
                      peakValue: widget.peakValue,
                      anim: _animCtrl,
                      hoveredIdx: _hoveredIdx,
                      repaint: _repaint,
                    ),
                  ),
                ),
                // 精准对齐绘图区坐标的占位锚点（用于单测验证指针与绘图区 X 映射零偏移）
                Positioned.fromRect(
                  rect: layout.plotRect,
                  child: const IgnorePointer(
                    child: SizedBox.expand(
                      key: Key('usage_trend_plot_area'),
                    ),
                  ),
                ),
                // 悬停/按压磁吸毛玻璃读数浮层（仅随 _hoveredIdx 局部更新，零整图重建）
                ValueListenableBuilder<int?>(
                  valueListenable: _hoveredIdx,
                  builder: (context, idx, _) {
                    if (idx == null || idx < 0 || idx >= widget.points.length) {
                      return const SizedBox.shrink();
                    }
                    final anchorX = layout.xOf(idx);
                    const estWidth = 196.0;
                    final placeLeft = anchorX > size.width * 0.56;
                    final left = placeLeft
                        ? math.max(6.0, anchorX - estWidth - 14.0)
                        : math.min(
                            math.max(6.0, size.width - estWidth - 6.0),
                            anchorX + 14.0,
                          );
                    return Positioned(
                      left: left,
                      top: math.max(4.0, layout.plotRect.top - 4.0),
                      child: IgnorePointer(
                        child: _TrackballTooltipCard(
                          palette: c,
                          point: widget.points[idx],
                          pointIndex: idx,
                          metric: widget.metric,
                          secondaryMetric:
                              _hasSecondary ? widget.secondaryMetric : null,
                          accent: widget.accent,
                          secondaryAccent: widget.secondaryAccent,
                          stackSeries: isStacked ? widget.stackSeries : const [],
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _TrendChartLayout {
  const _TrendChartLayout({
    required this.size,
    required this.plotRect,
    required this.centeredSlots,
    required this.count,
  });

  final Size size;
  final Rect plotRect;
  final bool centeredSlots;
  final int count;

  double xOf(int idx) {
    if (count <= 0) return plotRect.left;
    if (centeredSlots) {
      final slotW = plotRect.width / count;
      return plotRect.left + slotW * (idx + 0.5);
    }
    if (count == 1) return plotRect.left + plotRect.width * 0.5;
    return plotRect.left + (idx / (count - 1)) * plotRect.width;
  }

  int indexAtX(double x) {
    if (count <= 1) return 0;
    final rel = ((x - plotRect.left) / plotRect.width).clamp(0.0, 1.0);
    if (centeredSlots) {
      return (rel * count).floor().clamp(0, count - 1);
    }
    return (rel * (count - 1)).round().clamp(0, count - 1);
  }
}

class _QingyaTrendPainter extends CustomPainter {
  _QingyaTrendPainter({
    required this.palette,
    required this.layout,
    required this.points,
    required this.metric,
    required this.secondaryMetric,
    required this.style,
    required this.accent,
    required this.secondaryAccent,
    required this.stackSeries,
    required this.fromNormP,
    required this.toNormP,
    required this.fromNormS,
    required this.toNormS,
    required this.pCeiling,
    required this.sCeiling,
    required this.avgValue,
    required this.peakValue,
    required this.anim,
    required this.hoveredIdx,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final QingyaPalette palette;
  final _TrendChartLayout layout;
  final List<UsageTrendPoint> points;
  final UsageTrendMetric metric;
  final UsageTrendMetric? secondaryMetric;
  final UsageTrendStyle style;
  final Color accent;
  final Color? secondaryAccent;
  final List<UsageTrendStackSeries> stackSeries;
  final List<double> fromNormP;
  final List<double> toNormP;
  final List<double> fromNormS;
  final List<double> toNormS;
  final double pCeiling;
  final double sCeiling;
  final double avgValue;
  final double peakValue;
  final Animation<double> anim;
  final ValueNotifier<int?> hoveredIdx;

  void _paintText(
    Canvas canvas,
    String text,
    Offset anchor,
    TextStyle textStyle, {
    TextAlign align = TextAlign.left,
    double dxFactor = 0.0,
    double dyFactor = -0.5,
  }) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: textStyle),
      textDirection: TextDirection.ltr,
      textAlign: align,
      maxLines: 1,
    )..layout();
    tp.paint(
      canvas,
      Offset(anchor.dx + tp.width * dxFactor, anchor.dy + tp.height * dyFactor),
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final n = points.length;
    if (n == 0) return;

    final r = layout.plotRect;
    final t = Curves.easeOutCubic.transform(anim.value.clamp(0.0, 1.0));
    final activeIdx = hoveredIdx.value;
    final hasDual = secondaryMetric != null && secondaryAccent != null;
    final isStacked = style == UsageTrendStyle.stackedAgent ||
        style == UsageTrendStyle.stackedArea;

    // 1. 发丝虚线水平网格（4 等分整洁刻度，杜绝 108/216/324 怪数）+ 左右等宽刻度
    final axisStyle = qingyaMonoStyle(
      size: 9.8,
      weight: FontWeight.w500,
      color: palette.textTertiary,
    );
    final secAxisStyle = hasDual
        ? qingyaMonoStyle(
            size: 9.8,
            weight: FontWeight.w500,
            color: secondaryAccent!.withValues(alpha: 0.86),
          )
        : axisStyle;

    final baseGridPaint = Paint()
      ..color = palette.divider
      ..strokeWidth = 1.0;
    final dashGridPaint = Paint()
      ..color = palette.divider.withValues(alpha: palette.isDark ? 0.88 : 0.92)
      ..strokeWidth = 0.9;

    for (var i = 0; i <= 4; i++) {
      final ratio = i / 4.0;
      final y = (r.bottom - r.height * ratio).roundToDouble() + 0.5;
      if (i == 0) {
        canvas.drawLine(Offset(r.left, y), Offset(r.right, y), baseGridPaint);
      } else {
        _drawDashedLine(
          canvas,
          Offset(r.left, y),
          Offset(r.right, y),
          dashGridPaint,
          3.0,
          4.5,
        );
      }

      _paintText(
        canvas,
        formatUsageTrendAxis(metric, pCeiling * ratio),
        Offset(r.left - 8, y),
        axisStyle,
        align: TextAlign.right,
        dxFactor: -1.0,
      );

      if (hasDual) {
        _paintText(
          canvas,
          formatUsageTrendAxis(secondaryMetric!, sCeiling * ratio),
          Offset(r.right + 8, y),
          secAxisStyle,
          align: TextAlign.left,
          dxFactor: 0.0,
        );
      }
    }

    // 2. 横轴时间刻度 + 极淡纵向时间节奏发丝（手账坐标纸质感）
    final maxTicks = math.max(2, (r.width / 74.0).floor().clamp(2, 9));
    final step = math.max(1, (n / maxTicks).ceil());
    final vGuidePaint = Paint()
      ..color = palette.divider.withValues(alpha: palette.isDark ? 0.42 : 0.52)
      ..strokeWidth = 0.8;
    for (var i = 0; i < n; i++) {
      if (i == 0 || i == n - 1 || i % step == 0) {
        // 避免倒数第二刻度与最末刻度贴太近重叠
        if (i != n - 1 && n - 1 - i < (step * 0.55).ceil() && i != 0) {
          continue;
        }
        final x = layout.xOf(i);
        if (i > 0 && i < n - 1) {
          final snapX = x.roundToDouble() + 0.5;
          _drawDashedLine(
            canvas,
            Offset(snapX, r.top),
            Offset(snapX, r.bottom),
            vGuidePaint,
            2.0,
            5.0,
          );
        }
        final dxFactor = i == 0 ? 0.0 : (i == n - 1 ? -1.0 : -0.5);
        _paintText(
          canvas,
          points[i].label,
          Offset(x, r.bottom + 7),
          axisStyle,
          dxFactor: dxFactor,
          dyFactor: 0.0,
        );
      }
    }

    // 3. 当前帧归一化主/辅曲线插值
    final curP = <double>[
      for (var i = 0; i < n; i++)
        (i < fromNormP.length ? fromNormP[i] : 0.0) +
            ((i < toNormP.length ? toNormP[i] : 0.0) -
                    (i < fromNormP.length ? fromNormP[i] : 0.0)) *
                t,
    ];
    final curS = hasDual
        ? <double>[
            for (var i = 0; i < n; i++)
              (i < fromNormS.length ? fromNormS[i] : 0.0) +
                  ((i < toNormS.length ? toNormS[i] : 0.0) -
                          (i < fromNormS.length ? fromNormS[i] : 0.0)) *
                      t,
          ]
        : const <double>[];

    // 4. 绘制主序列形态
    if (style == UsageTrendStyle.stackedAgent) {
      final slotW = r.width / n;
      final barW = (slotW * 0.56).clamp(6.0, 28.0);
      for (var i = 0; i < n; i++) {
        final cx = layout.xOf(i);
        final dim = activeIdx != null && activeIdx != i;
        var accY = r.bottom;
        for (var si = 0; si < stackSeries.length; si++) {
          final series = stackSeries[si];
          final rawV = series.valueAt(i) * t;
          if (rawV <= 0) continue;
          final bh = (rawV / pCeiling).clamp(0.0, 1.0) * r.height;
          if (bh < 0.8) continue;
          final yTop = math.max(r.top, accY - bh);
          final isTop = si == stackSeries.length - 1 ||
              stackSeries.skip(si + 1).every((s) => s.valueAt(i) <= 0);
          final rect = Rect.fromLTRB(
            cx - barW / 2,
            yTop,
            cx + barW / 2,
            math.max(yTop + 0.6, accY - 0.8),
          );
          final rr = isTop
              ? RRect.fromRectAndCorners(
                  rect,
                  topLeft: const Radius.circular(3.5),
                  topRight: const Radius.circular(3.5),
                )
              : RRect.fromRectAndRadius(rect, Radius.zero);
          canvas.drawRRect(
            rr,
            Paint()
              ..color = series.color.withValues(alpha: dim ? 0.32 : 0.88),
          );
          accY = yTop;
        }
      }
    } else if (style == UsageTrendStyle.stackedArea) {
      var prevTops = List<double>.filled(n, r.bottom);
      for (final series in stackSeries) {
        final nextTops = <double>[];
        for (var i = 0; i < n; i++) {
          final v = series.valueAt(i) * t;
          final dy = (v / pCeiling).clamp(0.0, 1.0) * r.height;
          nextTops.add(math.max(r.top, prevTops[i] - dy));
        }
        final upperPts = [
          for (var i = 0; i < n; i++) Offset(layout.xOf(i), nextTops[i]),
        ];
        final upperPath = _buildMonotonicCubicPath(upperPts);
        final areaPath = Path.from(upperPath);
        for (var i = n - 1; i >= 0; i--) {
          areaPath.lineTo(layout.xOf(i), prevTops[i]);
        }
        areaPath.close();
        final sColor = series.color;
        canvas.drawPath(
          areaPath,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                sColor.withValues(alpha: palette.isDark ? 0.30 : 0.22),
                sColor.withValues(alpha: 0.03),
              ],
            ).createShader(r),
        );
        canvas.drawPath(
          upperPath,
          Paint()
            ..color = sColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5
            ..strokeCap = StrokeCap.round,
        );
        prevTops = nextTops;
      }
    } else if (style == UsageTrendStyle.bar) {
      final slotW = r.width / n;
      final barW = (slotW * 0.54).clamp(6.0, 28.0);
      for (var i = 0; i < n; i++) {
        final norm = curP[i];
        if (norm <= 0.001) continue;
        final cx = layout.xOf(i);
        final bh = math.max(2.0, norm * r.height);
        final yTop = r.bottom - bh;
        final dim = activeIdx != null && activeIdx != i;
        final rect = Rect.fromLTWH(cx - barW / 2, yTop, barW, bh);
        final paint = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              accent.withValues(
                alpha: dim ? 0.30 : (palette.isDark ? 0.90 : 0.86),
              ),
              accent.withValues(
                alpha: dim ? 0.10 : (palette.isDark ? 0.32 : 0.26),
              ),
            ],
          ).createShader(rect);
        canvas.drawRRect(
          RRect.fromRectAndCorners(
            rect,
            topLeft: const Radius.circular(3.5),
            topRight: const Radius.circular(3.5),
          ),
          paint,
        );
      }
    } else {
      // 平滑面积曲线（轻芽手账美学主形态：饱满柔光填充 + 零值休眠段自动柔化不染底轴）
      final linePts = <Offset>[
        for (var i = 0; i < n; i++)
          Offset(layout.xOf(i), r.bottom - curP[i] * r.height),
      ];
      final fullPath = _buildMonotonicCubicPath(linePts);
      final fillPath = Path.from(fullPath)
        ..lineTo(linePts.last.dx, r.bottom)
        ..lineTo(linePts.first.dx, r.bottom)
        ..close();

      canvas.drawPath(
        fillPath,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0.0, 0.58, 1.0],
            colors: [
              accent.withValues(alpha: palette.isDark ? 0.30 : 0.24),
              accent.withValues(alpha: palette.isDark ? 0.09 : 0.07),
              accent.withValues(alpha: 0.0),
            ],
          ).createShader(r),
      );

      final activeStrokePath = _buildMonotonicCubicPath(
        linePts,
        segmentFilter: (i) =>
            (i < toNormP.length && toNormP[i] > 0.0005) ||
            (i + 1 < toNormP.length && toNormP[i + 1] > 0.0005),
      );
      canvas.drawPath(
        activeStrokePath,
        Paint()
          ..color = accent
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.15
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );

      var peakIdx = 0;
      for (var i = 1; i < n; i++) {
        if (toNormP[i] > toNormP[peakIdx]) peakIdx = i;
      }

      // 均值手账虚线标尺（自动避让峰值侧，带半透微胶囊底衬避免压字）
      if (avgValue > 0 && peakValue > avgValue * 1.08) {
        final avgNorm = (avgValue / pCeiling).clamp(0.0, 1.0);
        final avgY = (r.bottom - avgNorm * r.height).roundToDouble() + 0.5;
        _drawDashedLine(
          canvas,
          Offset(r.left, avgY),
          Offset(r.right, avgY),
          Paint()
            ..color = accent.withValues(alpha: 0.42)
            ..strokeWidth = 1.0,
          4.5,
          4.0,
        );
        final avgText = '均值 ${formatUsageTrendValue(metric, avgValue)}';
        final avgTp = TextPainter(
          text: TextSpan(
            text: avgText,
            style: qingyaMonoStyle(
              size: 9.2,
              weight: FontWeight.w600,
              color: accent.withValues(alpha: 0.92),
            ),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
        final placeLeft = peakIdx >= n / 2;
        final pillW = avgTp.width + 10.0;
        final pillH = avgTp.height + 4.0;
        final pillX = placeLeft ? r.left + 6.0 : r.right - pillW - 6.0;
        final pillY = (avgY - pillH - 3.0).clamp(r.top + 2.0, r.bottom - pillH - 2.0);
        final pillRect = Rect.fromLTWH(pillX, pillY, pillW, pillH);
        final pillRRect = RRect.fromRectAndRadius(pillRect, const Radius.circular(4));
        canvas.drawRRect(
          pillRRect,
          Paint()..color = palette.card.withValues(alpha: 0.92),
        );
        canvas.drawRRect(
          pillRRect,
          Paint()
            ..color = accent.withValues(alpha: 0.24)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.8,
        );
        avgTp.paint(canvas, Offset(pillX + 5.0, pillY + 2.0));
      }

      // 稀疏序列在非零活跃点绘制克制的微空心采样节点（增强精密节奏感）
      if (n <= 24) {
        for (var i = 0; i < n; i++) {
          if (i == peakIdx || i == activeIdx) continue;
          if (i >= toNormP.length || toNormP[i] <= 0.001) continue;
          final pt = linePts[i];
          canvas.drawCircle(pt, 2.3, Paint()..color = palette.card);
          canvas.drawCircle(
            pt,
            2.3,
            Paint()
              ..color = accent.withValues(alpha: 0.78)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.4,
          );
        }
      }

      // 峰值嫩芽金花高光锚点 + 柔和胶囊标牌（呼应活跃日历繁芽初绽）
      if (peakValue > 0) {
        final pk = linePts[peakIdx];
        canvas.drawCircle(
          pk,
          8.0,
          Paint()
            ..color = palette.sproutBloomPetal
                .withValues(alpha: palette.isDark ? 0.24 : 0.16),
        );
        canvas.drawCircle(pk, 3.8, Paint()..color = palette.sproutBloomPetal);
        canvas.drawCircle(pk, 1.6, Paint()..color = palette.sproutBloomCore);

        final pkText = '✦ ${formatUsageTrendValue(metric, peakValue)}';
        final pkStyle = qingyaMonoStyle(
          size: 9.4,
          weight: FontWeight.w700,
          color: palette.sproutBloomPetal,
        );
        final tp = TextPainter(
          text: TextSpan(text: pkText, style: pkStyle),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
        final badgeW = tp.width + 10.0;
        final badgeH = tp.height + 4.0;
        final badgeX = (pk.dx - badgeW / 2)
            .clamp(r.left + 2.0, math.max(r.left + 2.0, r.right - badgeW - 2))
            .toDouble();
        final badgeY = math.max(1.5, pk.dy - badgeH - 8.0);
        final badgeRRect = RRect.fromRectAndRadius(
          Rect.fromLTWH(badgeX, badgeY, badgeW, badgeH),
          const Radius.circular(99),
        );
        canvas.drawRRect(
          badgeRRect,
          Paint()
            ..color = palette.sproutBloomPetal
                .withValues(alpha: palette.isDark ? 0.16 : 0.11),
        );
        tp.paint(canvas, Offset(badgeX + 5.0, badgeY + 2.0));
      }
    }

    // 5. 叠加辅指标（右轴细虚线 + 活跃空心圆环节点，零值休眠段不染底轴）
    if (hasDual && curS.length == n) {
      final secColor = secondaryAccent!;
      final secPts = <Offset>[
        for (var i = 0; i < n; i++)
          Offset(layout.xOf(i), r.bottom - curS[i] * r.height),
      ];
      final secPath = _buildMonotonicCubicPath(
        secPts,
        segmentFilter: (i) =>
            (i < toNormS.length && toNormS[i] > 0.0005) ||
            (i + 1 < toNormS.length && toNormS[i + 1] > 0.0005),
      );
      _drawDashedPath(
        canvas,
        secPath,
        Paint()
          ..color = secColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.65
          ..strokeCap = StrokeCap.round,
        5.0,
        4.0,
      );

      final showAllDots = n <= 32;
      for (var i = 0; i < n; i++) {
        final isH = activeIdx == i;
        final isZero = i < toNormS.length && toNormS[i] <= 0.0005;
        if ((!showAllDots || isZero) && !isH) continue;
        final pt = secPts[i];
        final radius = isH ? 4.2 : 2.6;
        canvas.drawCircle(pt, radius, Paint()..color = palette.card);
        canvas.drawCircle(
          pt,
          radius,
          Paint()
            ..color = secColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = isH ? 2.1 : 1.45,
        );
      }
    }

    // 6. 悬停/按压垂直细虚线准星 + 主指标发光空心锚点
    if (activeIdx != null && activeIdx >= 0 && activeIdx < n) {
      final cx = layout.xOf(activeIdx);
      final snapX = cx.roundToDouble() + 0.5;
      _drawDashedLine(
        canvas,
        Offset(snapX, r.top),
        Offset(snapX, r.bottom),
        Paint()
          ..color = accent.withValues(alpha: 0.52)
          ..strokeWidth = 1.15,
        3.5,
        3.0,
      );

      if (!isStacked) {
        final py = r.bottom - curP[activeIdx] * r.height;
        final pt = Offset(cx, py);
        canvas.drawCircle(
          pt,
          7.2,
          Paint()..color = accent.withValues(alpha: 0.18),
        );
        canvas.drawCircle(pt, 4.2, Paint()..color = palette.card);
        canvas.drawCircle(
          pt,
          4.2,
          Paint()
            ..color = accent
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.2,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QingyaTrendPainter oldDelegate) {
    return oldDelegate.palette != palette ||
        oldDelegate.metric != metric ||
        oldDelegate.secondaryMetric != secondaryMetric ||
        oldDelegate.style != style ||
        oldDelegate.accent != accent ||
        oldDelegate.secondaryAccent != secondaryAccent ||
        oldDelegate.pCeiling != pCeiling ||
        oldDelegate.sCeiling != sCeiling ||
        !identical(oldDelegate.stackSeries, stackSeries) ||
        !identical(oldDelegate.points, points) ||
        !identical(oldDelegate.toNormP, toNormP) ||
        !identical(oldDelegate.toNormS, toNormS);
  }
}

/// 计算 4 等分整洁刻度上限（每格步长均为 1/1.5/2/2.5/3/4/5/6/8/10 × 10^k，杜绝 108/216/324 怪数）。
double _niceAxisCeiling(double maxVal) {
  if (maxVal <= 0) return 12.0;
  final rawStep = (maxVal * 1.10) / 4.0;
  final exp = (math.log(rawStep) / math.ln10).floor();
  final mag = math.pow(10.0, exp).toDouble();
  final norm = rawStep / mag;
  final double nice;
  if (norm <= 1.0) {
    nice = 1.0;
  } else if (norm <= 1.5) {
    nice = 1.5;
  } else if (norm <= 2.0) {
    nice = 2.0;
  } else if (norm <= 2.5) {
    nice = 2.5;
  } else if (norm <= 3.0) {
    nice = 3.0;
  } else if (norm <= 4.0) {
    nice = 4.0;
  } else if (norm <= 5.0) {
    nice = 5.0;
  } else if (norm <= 6.0) {
    nice = 6.0;
  } else if (norm <= 8.0) {
    nice = 8.0;
  } else {
    nice = 10.0;
  }
  return nice * mag * 4.0;
}

/// Fritsch-Carlson 单调三次样条路径：平滑自然且严格不过冲跌破零基线。
/// 传入 [segmentFilter] 可仅绘制活跃非零段，避免连续零值区把底轴染成彩色。
Path _buildMonotonicCubicPath(
  List<Offset> pts, {
  bool Function(int segIndex)? segmentFilter,
}) {
  final path = Path();
  final n = pts.length;
  if (n == 0) return path;
  if (n == 1) {
    path.moveTo(pts.first.dx, pts.first.dy);
    return path;
  }
  if (n == 2) {
    if (segmentFilter == null || segmentFilter(0)) {
      path.moveTo(pts[0].dx, pts[0].dy);
      path.lineTo(pts[1].dx, pts[1].dy);
    }
    return path;
  }

  final dx = List<double>.filled(n - 1, 0);
  final m = List<double>.filled(n - 1, 0);
  for (var i = 0; i < n - 1; i++) {
    dx[i] = pts[i + 1].dx - pts[i].dx;
    final dy = pts[i + 1].dy - pts[i].dy;
    m[i] = dx[i].abs() < 1e-6 ? 0.0 : dy / dx[i];
  }

  final tangents = List<double>.filled(n, 0);
  tangents[0] = m[0];
  tangents[n - 1] = m[n - 2];
  for (var i = 1; i < n - 1; i++) {
    if (m[i - 1] * m[i] <= 0) {
      tangents[i] = 0.0;
    } else {
      tangents[i] = (m[i - 1] + m[i]) * 0.5;
    }
  }

  for (var i = 0; i < n - 1; i++) {
    if (m[i].abs() < 1e-6) {
      tangents[i] = 0.0;
      tangents[i + 1] = 0.0;
    } else {
      final a = tangents[i] / m[i];
      final b = tangents[i + 1] / m[i];
      final s = a * a + b * b;
      if (s > 9.0) {
        final tau = 3.0 / math.sqrt(s);
        tangents[i] = tau * a * m[i];
        tangents[i + 1] = tau * b * m[i];
      }
    }
  }

  var penDown = false;
  for (var i = 0; i < n - 1; i++) {
    if (segmentFilter != null && !segmentFilter(i)) {
      penDown = false;
      continue;
    }
    if (!penDown) {
      path.moveTo(pts[i].dx, pts[i].dy);
      penDown = true;
    }
    final h = dx[i] / 3.0;
    path.cubicTo(
      pts[i].dx + h,
      pts[i].dy + tangents[i] * h,
      pts[i + 1].dx - h,
      pts[i + 1].dy - tangents[i + 1] * h,
      pts[i + 1].dx,
      pts[i + 1].dy,
    );
  }
  return path;
}

void _drawDashedLine(
  Canvas canvas,
  Offset start,
  Offset end,
  Paint paint,
  double dash,
  double gap,
) {
  final total = (end - start).distance;
  if (total <= 0) return;
  final dir = (end - start) / total;
  var dist = 0.0;
  while (dist < total) {
    final next = math.min(dist + dash, total);
    canvas.drawLine(start + dir * dist, start + dir * next, paint);
    dist += dash + gap;
  }
}

void _drawDashedPath(
  Canvas canvas,
  Path source,
  Paint paint,
  double dash,
  double gap,
) {
  for (final metric in source.computeMetrics()) {
    var dist = 0.0;
    while (dist < metric.length) {
      final next = math.min(dist + dash, metric.length);
      canvas.drawPath(metric.extractPath(dist, next), paint);
      dist += dash + gap;
    }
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
    this.multiDimStack = false,
  });

  final UsageTrendStyle value;
  final bool canStack;
  final bool multiDimStack;
  final ValueChanged<UsageTrendStyle> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final options = <(UsageTrendStyle, IconData, String)>[
      (UsageTrendStyle.area, Icons.show_chart_rounded, '曲线面积'),
      (UsageTrendStyle.bar, Icons.bar_chart_rounded, '柱状图'),
      if (canStack)
        (
          UsageTrendStyle.stackedAgent,
          Icons.stacked_bar_chart_rounded,
          multiDimStack ? '堆叠图' : '按渠道堆叠',
        ),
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
    required this.pointIndex,
    required this.metric,
    required this.accent,
    required this.stackSeries,
    this.secondaryMetric,
    this.secondaryAccent,
  });

  final QingyaPalette palette;
  final UsageTrendPoint point;
  final int pointIndex;
  final UsageTrendMetric metric;
  final UsageTrendMetric? secondaryMetric;
  final Color accent;
  final Color? secondaryAccent;
  final List<UsageTrendStackSeries> stackSeries;

  @override
  Widget build(BuildContext context) {
    final c = palette;
    final bg = c.isDark ? const Color(0xF022222A) : const Color(0xF51C1917);
    const fg = Color(0xFFF6F5F2);
    const sub = Color(0xB8F6F5F2);

    final activeItems = <({String label, Color color, double value, bool isOther})>[
      for (final s in stackSeries)
        if (s.valueAt(pointIndex) > 0)
          (
            label: s.label,
            color: s.color,
            value: s.valueAt(pointIndex),
            isOther: s.isOther,
          ),
    ]..sort((a, b) {
        if (a.isOther != b.isOther) return a.isOther ? 1 : -1;
        return b.value.compareTo(a.value);
      });
    final activeTotal = activeItems.fold<double>(0.0, (s, e) => s + e.value);

    final showExtraCost = metric == UsageTrendMetric.tokens &&
        secondaryMetric != UsageTrendMetric.cost &&
        point.metrics.estimatedCostUsd != null;

    return Container(
      constraints: const BoxConstraints(minWidth: 148, maxWidth: 232),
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
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  point.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: sub,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (point.metrics.eventCount > 0 &&
                  metric != UsageTrendMetric.events &&
                  secondaryMetric != UsageTrendMetric.events) ...[
                const SizedBox(width: 8),
                Text(
                  '${point.metrics.eventCount}次',
                  style: const TextStyle(
                    fontSize: 10,
                    color: sub,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 5),
          // 主指标读数行（实心色点）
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
              if (secondaryMetric != null) ...[
                Text(
                  usageTrendMetricLabel(metric),
                  style: const TextStyle(fontSize: 10.5, color: sub),
                ),
                const SizedBox(width: 8),
              ],
              Text(
                formatUsageTrendValue(metric, point.valueOf(metric)),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: fg,
                  fontFeatures: kTabularFigures,
                ),
              ),
              if (showExtraCost && secondaryMetric == null) ...[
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
            ],
          ),
          // 辅指标读数行（空心圆环色标）
          if (secondaryMetric != null && secondaryAccent != null) ...[
            const SizedBox(height: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: secondaryAccent!, width: 1.7),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  usageTrendMetricLabel(secondaryMetric!),
                  style: const TextStyle(fontSize: 10.5, color: sub),
                ),
                const SizedBox(width: 8),
                Text(
                  formatUsageTrendValue(
                    secondaryMetric!,
                    point.valueOf(secondaryMetric!),
                  ),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: fg,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
          ],
          if (showExtraCost && secondaryMetric != null) ...[
            const SizedBox(height: 5),
            Container(height: 1, color: Colors.white.withValues(alpha: 0.1)),
            const SizedBox(height: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  '同期费用',
                  style: TextStyle(fontSize: 10, color: sub),
                ),
                const SizedBox(width: 8),
                Text(
                  formatUsd(
                    point.metrics.estimatedCostUsd,
                    priced: point.metrics.priced,
                  ),
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: fg,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
          ],
          if (activeItems.isNotEmpty) ...[
            const SizedBox(height: 6),
            Container(height: 1, color: Colors.white.withValues(alpha: 0.1)),
            const SizedBox(height: 5),
            for (final item in activeItems)
              Padding(
                padding: const EdgeInsets.only(bottom: 2.5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: item.color,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        item.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 10.5, color: sub),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      formatUsageTrendValue(metric, item.value),
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: fg,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    if (activeItems.length > 1 && activeTotal > 0) ...[
                      const SizedBox(width: 4),
                      Text(
                        '${(item.value / activeTotal * 100).round()}%',
                        style: const TextStyle(
                          fontSize: 9.5,
                          color: sub,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// 轻量纯矢量迷你趋势曲线（与主趋势图共享单调平滑贝塞尔引擎，用于设备近 7 天、手机首屏与单会话曲线）。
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

class _MiniTrendChartState extends State<MiniTrendChart>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animCtrl;
  final ValueNotifier<int?> _hoveredIdx = ValueNotifier<int?>(null);
  late final Listenable _repaint = Listenable.merge([_animCtrl, _hoveredIdx]);
  String _lastSig = '';

  String _sig(List<String> labels, int len) {
    if (labels.isEmpty) return '$len';
    return '$len|${labels.first}|${labels.last}';
  }

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 340),
    );
    _lastSig = _sig(widget.labels, widget.values.length);
    _animCtrl.forward();
  }

  @override
  void didUpdateWidget(covariant MiniTrendChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_hoveredIdx.value != null &&
        _hoveredIdx.value! >= widget.values.length) {
      _hoveredIdx.value = null;
    }
    final nextSig = _sig(widget.labels, widget.values.length);
    if (nextSig != _lastSig) {
      _lastSig = nextSig;
      if (QingyaMotion.isReduced(context)) {
        _animCtrl.value = 1.0;
      } else {
        _animCtrl.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _animCtrl.dispose();
    _hoveredIdx.dispose();
    super.dispose();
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

    if (QingyaMotion.isReduced(context) && _animCtrl.value < 1.0) {
      _animCtrl.value = 1.0;
    }

    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth.isFinite ? constraints.maxWidth : 240.0;
          final h = widget.height;
          const padL = 8.0;
          const padR = 8.0;
          const padT = 10.0;
          const padB = 20.0;
          final plot = Rect.fromLTWH(
            padL,
            padT,
            math.max(1.0, w - padL - padR),
            math.max(1.0, h - padT - padB),
          );
          final n = widget.values.length;

          void updateAt(double dx) {
            if (n <= 1) {
              _hoveredIdx.value = 0;
              return;
            }
            final rel = ((dx - plot.left) / plot.width).clamp(0.0, 1.0);
            final idx = (rel * (n - 1)).round().clamp(0, n - 1);
            if (_hoveredIdx.value != idx) _hoveredIdx.value = idx;
          }

          return MouseRegion(
            cursor: SystemMouseCursors.precise,
            onHover: (e) => updateAt(e.localPosition.dx),
            onExit: (_) => _hoveredIdx.value = null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (d) => updateAt(d.localPosition.dx),
              onHorizontalDragUpdate: (d) => updateAt(d.localPosition.dx),
              onHorizontalDragEnd: (_) => _hoveredIdx.value = null,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _MiniTrendPainter(
                        palette: c,
                        plotRect: plot,
                        labels: widget.labels,
                        values: widget.values,
                        accent: accent,
                        anim: _animCtrl,
                        hoveredIdx: _hoveredIdx,
                        repaint: _repaint,
                      ),
                    ),
                  ),
                  ValueListenableBuilder<int?>(
                    valueListenable: _hoveredIdx,
                    builder: (context, idx, _) {
                      if (idx == null || idx < 0 || idx >= n) {
                        return const SizedBox.shrink();
                      }
                      final x = n <= 1
                          ? plot.center.dx
                          : plot.left + (idx / (n - 1)) * plot.width;
                      final label =
                          idx < widget.labels.length ? widget.labels[idx] : '$idx';
                      final left = (x - 48.0)
                          .clamp(4.0, math.max(4.0, w - 104.0))
                          .toDouble();
                      return Positioned(
                        left: left,
                        top: 2,
                        child: IgnorePointer(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: c.isDark
                                  ? const Color(0xF022222A)
                                  : const Color(0xF51C1917),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.12),
                              ),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  label,
                                  style: const TextStyle(
                                    fontSize: 9.5,
                                    color: Color(0xB8F6F5F2),
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                                Text(
                                  widget.valueFormatter(widget.values[idx]),
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w800,
                                    color: Color(0xFFF6F5F2),
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _MiniTrendPainter extends CustomPainter {
  _MiniTrendPainter({
    required this.palette,
    required this.plotRect,
    required this.labels,
    required this.values,
    required this.accent,
    required this.anim,
    required this.hoveredIdx,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final QingyaPalette palette;
  final Rect plotRect;
  final List<String> labels;
  final List<double> values;
  final Color accent;
  final Animation<double> anim;
  final ValueNotifier<int?> hoveredIdx;

  @override
  void paint(Canvas canvas, Size size) {
    final n = values.length;
    if (n == 0) return;

    final maxV = values.reduce(math.max);
    final ceil = maxV <= 0 ? 1.0 : _niceAxisCeiling(maxV);
    final t = Curves.easeOutCubic.transform(anim.value.clamp(0.0, 1.0));

    // 底基线与一条轻虚线中位网格
    canvas.drawLine(
      Offset(plotRect.left, plotRect.bottom),
      Offset(plotRect.right, plotRect.bottom),
      Paint()
        ..color = palette.divider
        ..strokeWidth = 1.0,
    );
    _drawDashedLine(
      canvas,
      Offset(plotRect.left, plotRect.top + plotRect.height * 0.5),
      Offset(plotRect.right, plotRect.top + plotRect.height * 0.5),
      Paint()
        ..color = palette.divider.withValues(alpha: 0.75)
        ..strokeWidth = 0.9,
      3.0,
      3.5,
    );

    final pts = <Offset>[
      for (var i = 0; i < n; i++)
        Offset(
          n <= 1
              ? plotRect.center.dx
              : plotRect.left + (i / (n - 1)) * plotRect.width,
          plotRect.bottom - ((values[i] / ceil).clamp(0.0, 1.0) * t) * plotRect.height,
        ),
    ];

    final linePath = _buildMonotonicCubicPath(pts);
    final fillPath = Path.from(linePath)
      ..lineTo(pts.last.dx, plotRect.bottom)
      ..lineTo(pts.first.dx, plotRect.bottom)
      ..close();

    canvas.drawPath(
      fillPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            accent.withValues(alpha: palette.isDark ? 0.28 : 0.20),
            accent.withValues(alpha: 0.0),
          ],
        ).createShader(plotRect),
    );
    canvas.drawPath(
      linePath,
      Paint()
        ..color = accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );

    if (n <= 10) {
      for (final pt in pts) {
        canvas.drawCircle(pt, 2.5, Paint()..color = palette.card);
        canvas.drawCircle(
          pt,
          2.5,
          Paint()
            ..color = accent
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6,
        );
      }
    }

    // 底部起止与中段标签
    final labelStyle = qingyaMonoStyle(
      size: 9.2,
      color: palette.textTertiary,
    );
    final tickIndices = n <= 4
        ? [for (var i = 0; i < n; i++) i]
        : <int>[0, (n / 2).floor(), n - 1];
    for (final idx in tickIndices) {
      if (idx >= labels.length) continue;
      final tp = TextPainter(
        text: TextSpan(text: labels[idx], style: labelStyle),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      final x = pts[idx].dx;
      final lx = idx == 0
          ? x
          : (idx == n - 1 ? x - tp.width : x - tp.width * 0.5);
      tp.paint(canvas, Offset(lx, plotRect.bottom + 5));
    }

    final active = hoveredIdx.value;
    if (active != null && active >= 0 && active < n) {
      final pt = pts[active];
      _drawDashedLine(
        canvas,
        Offset(pt.dx, plotRect.top),
        Offset(pt.dx, plotRect.bottom),
        Paint()
          ..color = accent.withValues(alpha: 0.50)
          ..strokeWidth = 1.0,
        3.0,
        3.0,
      );
      canvas.drawCircle(pt, 4.0, Paint()..color = palette.card);
      canvas.drawCircle(
        pt,
        4.0,
        Paint()
          ..color = accent
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MiniTrendPainter oldDelegate) =>
      oldDelegate.palette != palette ||
      oldDelegate.accent != accent ||
      !identical(oldDelegate.values, values);
}
