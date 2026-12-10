import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../common/model_icon.dart';
import '../empty_state.dart';
import 'usage_trend_chart.dart';

/// 固定槽位多维排行矩阵：
/// - 桌面端固定 2×2 等高展示「模型 / 渠道」与「项目 / 设备」，形成空间肌肉记忆
/// - 底部整行细进度条清晰呈现相对占比，避免行内挤占模型名；选中项轻抬起并淡化同组非选中项
class MultiDimRankingGrid extends StatelessWidget {
  const MultiDimRankingGrid({
    super.key,
    required this.metric,
    required this.modelGroups,
    required this.agentGroups,
    required this.projectGroups,
    required this.machineGroups,
    this.selectedAgent,
    this.selectedMachineLabel,
    this.onTapModel,
    this.onTapAgent,
    this.onTapProject,
    this.onTapMachine,
  });

  final UsageTrendMetric metric;
  final List<UsageBreakdownGroup> modelGroups;
  final List<UsageBreakdownGroup> agentGroups;
  final List<UsageBreakdownGroup> projectGroups;
  final List<UsageBreakdownGroup> machineGroups;
  final String? selectedAgent;
  final String? selectedMachineLabel;
  final void Function(UsageBreakdownGroup g)? onTapModel;
  final void Function(UsageBreakdownGroup g)? onTapAgent;
  final void Function(UsageBreakdownGroup g)? onTapProject;
  final void Function(UsageBreakdownGroup g)? onTapMachine;

  @override
  Widget build(BuildContext context) {
    final modelCard = RankingSlotCard(
      title: '模型排行',
      dimension: 'model',
      metric: metric,
      groups: modelGroups,
      onTapGroup: onTapModel,
    );
    final agentCard = RankingSlotCard(
      title: '渠道排行',
      dimension: 'agent',
      metric: metric,
      groups: agentGroups,
      selectedKey: selectedAgent,
      onTapGroup: onTapAgent,
    );
    final projectCard = RankingSlotCard(
      title: '项目排行',
      dimension: 'project',
      metric: metric,
      groups: projectGroups,
      onTapGroup: onTapProject,
    );
    final machineCard = RankingSlotCard(
      title: '设备排行',
      dimension: 'machine',
      metric: metric,
      groups: machineGroups,
      selectedKey: selectedMachineLabel,
      onTapGroup: onTapMachine,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        if (maxW < 780) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              modelCard,
              const SizedBox(height: 14),
              agentCard,
              const SizedBox(height: 14),
              projectCard,
              const SizedBox(height: 14),
              machineCard,
            ],
          );
        }

        // 超宽屏（2K / 1080p 全屏）一字排开 4 列全景排行，一览四维数据
        if (maxW >= 1520) {
          const ultraRowHeight = 368.0;
          return SizedBox(
            height: ultraRowHeight,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: RankingSlotCard(
                    title: '模型排行',
                    dimension: 'model',
                    metric: metric,
                    groups: modelGroups,
                    expandChild: true,
                    onTapGroup: onTapModel,
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: RankingSlotCard(
                    title: '渠道排行',
                    dimension: 'agent',
                    metric: metric,
                    groups: agentGroups,
                    selectedKey: selectedAgent,
                    expandChild: true,
                    onTapGroup: onTapAgent,
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: RankingSlotCard(
                    title: '项目排行',
                    dimension: 'project',
                    metric: metric,
                    groups: projectGroups,
                    expandChild: true,
                    onTapGroup: onTapProject,
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: RankingSlotCard(
                    title: '设备排行',
                    dimension: 'machine',
                    metric: metric,
                    groups: machineGroups,
                    selectedKey: selectedMachineLabel,
                    expandChild: true,
                    onTapGroup: onTapMachine,
                  ),
                ),
              ],
            ),
          );
        }

        const fixedRowHeight = 312.0;
        return Column(
          children: [
            SizedBox(
              height: fixedRowHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: RankingSlotCard(
                      title: '模型排行',
                      dimension: 'model',
                      metric: metric,
                      groups: modelGroups,
                      expandChild: true,
                      onTapGroup: onTapModel,
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: RankingSlotCard(
                      title: '渠道排行',
                      dimension: 'agent',
                      metric: metric,
                      groups: agentGroups,
                      selectedKey: selectedAgent,
                      expandChild: true,
                      onTapGroup: onTapAgent,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: fixedRowHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: RankingSlotCard(
                      title: '项目排行',
                      dimension: 'project',
                      metric: metric,
                      groups: projectGroups,
                      expandChild: true,
                      onTapGroup: onTapProject,
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: RankingSlotCard(
                      title: '设备排行',
                      dimension: 'machine',
                      metric: metric,
                      groups: machineGroups,
                      selectedKey: selectedMachineLabel,
                      expandChild: true,
                      onTapGroup: onTapMachine,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class RankingSlotCard extends StatefulWidget {
  const RankingSlotCard({
    super.key,
    required this.title,
    required this.dimension,
    required this.metric,
    required this.groups,
    this.selectedKey,
    this.expandChild = false,
    this.onTapGroup,
  });

  final String title;
  final String dimension;
  final UsageTrendMetric metric;
  final List<UsageBreakdownGroup> groups;
  final String? selectedKey;
  final bool expandChild;
  final void Function(UsageBreakdownGroup group)? onTapGroup;

  @override
  State<RankingSlotCard> createState() => _RankingSlotCardState();
}

class _RankingSlotCardState extends State<RankingSlotCard> {
  int? _hoveredIdx;

  double _valueOf(UsageMetrics m) => switch (widget.metric) {
        UsageTrendMetric.tokens => m.realUsage.toDouble(),
        UsageTrendMetric.cost => m.estimatedCostUsd ?? 0.0,
        UsageTrendMetric.events => m.eventCount.toDouble(),
        UsageTrendMetric.hitRate => (m.cacheHitRate ?? 0.0) * 100.0,
        UsageTrendMetric.tps => m.avgTps ?? 0.0,
        UsageTrendMetric.ttft => (m.avgTtftMs ?? 0).toDouble(),
      };

  bool _hasMetricValue(UsageMetrics m) => switch (widget.metric) {
        UsageTrendMetric.tps => m.avgTps != null && m.avgTps! > 0,
        UsageTrendMetric.ttft => m.avgTtftMs != null && m.avgTtftMs! > 0,
        _ => true,
      };

  bool get _isAdditiveMetric =>
      widget.metric == UsageTrendMetric.tokens ||
      widget.metric == UsageTrendMetric.cost ||
      widget.metric == UsageTrendMetric.events;

  String _formatMetric(UsageMetrics m) => switch (widget.metric) {
        UsageTrendMetric.tokens => formatTokens(m.realUsage, empty: '0'),
        UsageTrendMetric.cost =>
          formatUsd(m.estimatedCostUsd, priced: m.priced),
        UsageTrendMetric.events => '${m.eventCount}',
        UsageTrendMetric.hitRate => formatPercent(m.cacheHitRate),
        UsageTrendMetric.tps => formatTps(m.avgTps),
        UsageTrendMetric.ttft => formatTtftMs(m.avgTtftMs),
      };

  String _displayName(UsageBreakdownGroup g) {
    final k = g.key.trim();
    if (k.isEmpty) return '未命名';
    if (widget.dimension == 'agent') return agentDisplayName(k);
    if (widget.dimension == 'project') {
      final parts = k.split('\x1f');
      final rawPath = parts.length > 1 ? parts[1] : k;
      final norm = rawPath.replaceAll('\\', '/').trim();
      final segs = norm.split('/').where((e) => e.isNotEmpty).toList();
      return segs.isEmpty ? norm : segs.last;
    }
    return k;
  }

  String? _subLabel(UsageBreakdownGroup g) {
    if (widget.dimension == 'project') {
      final parts = g.key.split('\x1f');
      if (parts.length > 1 && parts[0].trim().isNotEmpty) {
        return parts[0].trim();
      }
    }
    return null;
  }

  Color _itemColor(QingyaPalette c, UsageBreakdownGroup g, int index) {
    if (widget.dimension == 'agent') return c.agentColor(g.key);
    return c.chartSeries[index % c.chartSeries.length];
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final sorted = [...widget.groups]..sort((a, b) {
        final aHas = _hasMetricValue(a.metrics);
        final bHas = _hasMetricValue(b.metrics);
        if (aHas != bHas) return aHas ? -1 : 1;
        if (widget.metric == UsageTrendMetric.ttft) {
          return _valueOf(a.metrics).compareTo(_valueOf(b.metrics));
        }
        return _valueOf(b.metrics).compareTo(_valueOf(a.metrics));
      });
    final top = sorted.take(widget.expandChild ? 10 : 6).toList();
    final total = sorted.fold<double>(
      0.0,
      (sum, g) => sum + math.max(0.0, _valueOf(g.metrics)),
    );
    final peak = top.isEmpty
        ? 1.0
        : math.max(
            1e-9,
            top.map((g) => _valueOf(g.metrics)).reduce(math.max),
          );
    final hasSelection =
        widget.selectedKey != null && widget.selectedKey!.trim().isNotEmpty;
    final showRibbon = _isAdditiveMetric && total > 0 && top.isNotEmpty;

    String? trailingText;
    if (sorted.isNotEmpty) {
      if (showRibbon && sorted.length >= 3) {
        final top3Sum = sorted
            .take(3)
            .fold<double>(0.0, (sum, g) => sum + math.max(0.0, _valueOf(g.metrics)));
        final top3Pct = (top3Sum / total * 100).round().clamp(0, 100);
        trailingText = 'Top 3 占 $top3Pct%';
      } else {
        trailingText = '${sorted.length} 项';
      }
    }

    Widget? ribbonWidget;
    if (showRibbon) {
      final visibleRibbon = <({int index, double value, Color color})>[
        for (var i = 0; i < top.length && i < 6; i++)
          if (_valueOf(top[i].metrics) > 0)
            (
              index: i,
              value: _valueOf(top[i].metrics),
              color: _itemColor(c, top[i], i),
            ),
      ];
      final covered = visibleRibbon.fold<double>(0.0, (s, e) => s + e.value);
      final remainder = math.max(0.0, total - covered);
      if (visibleRibbon.isNotEmpty) {
        ribbonWidget = Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: SizedBox(
            height: 8,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                for (var k = 0; k < visibleRibbon.length; k++) ...[
                  if (k > 0) const SizedBox(width: 2.5),
                  Builder(
                    builder: (_) {
                      final seg = visibleRibbon[k];
                      final isH = _hoveredIdx == seg.index;
                      final isDim =
                          _hoveredIdx != null && _hoveredIdx != seg.index;
                      return Expanded(
                        flex: ((seg.value / total) * 1000)
                            .round()
                            .clamp(22, 1000),
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          onEnter: (_) =>
                              setState(() => _hoveredIdx = seg.index),
                          onExit: (_) => setState(() => _hoveredIdx = null),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onTapGroup == null
                                ? null
                                : () => widget.onTapGroup!(top[seg.index]),
                            child: Center(
                              child: AnimatedOpacity(
                                duration: QingyaMotion.duration(
                                  context,
                                  QingyaMotion.fast,
                                ),
                                opacity: isDim ? 0.25 : 1.0,
                                child: AnimatedContainer(
                                  duration: QingyaMotion.duration(
                                    context,
                                    QingyaMotion.fast,
                                  ),
                                  height: isH ? 7.5 : 5.0,
                                  decoration: BoxDecoration(
                                    color: seg.color,
                                    borderRadius: BorderRadius.circular(
                                      QingyaRadius.pill,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ],
                if (remainder > total * 0.015) ...[
                  const SizedBox(width: 2.5),
                  Expanded(
                    flex: ((remainder / total) * 1000).round().clamp(16, 1000),
                    child: Center(
                      child: AnimatedOpacity(
                        duration:
                            QingyaMotion.duration(context, QingyaMotion.fast),
                        opacity: _hoveredIdx != null ? 0.22 : 0.72,
                        child: Container(
                          height: 5.0,
                          decoration: BoxDecoration(
                            color: c.surfaceSubtle,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      }
    }

    Widget body;
    if (top.isEmpty) {
      body = const Center(
        child: EmptyState(
          compact: true,
          icon: Icons.bar_chart_rounded,
          title: '暂无排行数据',
        ),
      );
    } else {
      final list = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < top.length; i++) ...[
            if (i > 0) const SizedBox(height: 3),
            _RankingRowItem(
              name: _displayName(top[i]),
              subtitle: _subLabel(top[i]),
              valueText: _formatMetric(top[i].metrics),
              valueColor: switch (widget.metric) {
                UsageTrendMetric.hitRate =>
                  c.cacheRateColor(top[i].metrics.cacheHitRate),
                UsageTrendMetric.tps => c.tpsColor(top[i].metrics.avgTps),
                UsageTrendMetric.ttft => c.ttftColor(top[i].metrics.avgTtftMs),
                _ => c.textPrimary,
              },
              shareText: switch (widget.metric) {
                UsageTrendMetric.hitRate =>
                  formatTokens(top[i].metrics.realUsage, empty: '0'),
                UsageTrendMetric.tps => top[i].metrics.tpsCount > 0
                    ? '${top[i].metrics.tpsCount} 次'
                    : '',
                UsageTrendMetric.ttft => top[i].metrics.ttftCount > 0
                    ? '${top[i].metrics.ttftCount} 次'
                    : '',
                _ => total > 0
                    ? '${(_valueOf(top[i].metrics) / total * 100).toStringAsFixed(0)}%'
                    : '0%',
              },
              barRatio: !_hasMetricValue(top[i].metrics)
                  ? 0.0
                  : (_valueOf(top[i].metrics) / peak).clamp(0.04, 1.0),
              dotColor: showRibbon
                  ? _itemColor(c, top[i], i)
                  : (widget.dimension == 'agent'
                      ? c.agentColor(top[i].key)
                      : (widget.dimension == 'model'
                          ? c.chartSeries[i % c.chartSeries.length]
                          : null)),
              agentSlug: widget.dimension == 'agent' ? top[i].key : null,
              modelName: widget.dimension == 'model' ? top[i].key : null,
              selected: hasSelection &&
                  top[i].key.toLowerCase() == widget.selectedKey!.toLowerCase(),
              hovered: _hoveredIdx == i,
              dimmed: (hasSelection &&
                      top[i].key.toLowerCase() !=
                          widget.selectedKey!.toLowerCase()) ||
                  (_hoveredIdx != null && _hoveredIdx != i),
              monoName: widget.dimension == 'model',
              onHover: showRibbon
                  ? (inside) =>
                      setState(() => _hoveredIdx = inside ? i : null)
                  : null,
              onTap: widget.onTapGroup == null
                  ? null
                  : () => widget.onTapGroup!(top[i]),
            ),
          ],
        ],
      );
      if (widget.expandChild) {
        body = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (ribbonWidget != null) ribbonWidget,
            Expanded(
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                child: list,
              ),
            ),
          ],
        );
      } else {
        body = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (ribbonWidget != null) ribbonWidget,
            list,
          ],
        );
      }
    }

    return DashboardCard(
      title: widget.title,
      expandChild: widget.expandChild,
      trailing: trailingText != null
          ? Text(
              trailingText,
              style: TextStyle(
                fontSize: 11.5,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            )
          : null,
      child: body,
    );
  }
}

class _RankingRowItem extends StatelessWidget {
  const _RankingRowItem({
    required this.name,
    required this.valueText,
    required this.valueColor,
    required this.shareText,
    required this.barRatio,
    this.subtitle,
    this.dotColor,
    this.agentSlug,
    this.modelName,
    this.selected = false,
    this.hovered = false,
    this.dimmed = false,
    this.monoName = false,
    this.onHover,
    this.onTap,
  });

  final String name;
  final String? subtitle;
  final String valueText;
  final Color valueColor;
  final String shareText;
  final double barRatio;
  final Color? dotColor;
  final String? agentSlug;
  final String? modelName;
  final bool selected;
  final bool hovered;
  final bool dimmed;
  final bool monoName;
  final ValueChanged<bool>? onHover;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final rowContent = QingyaTapScale(
      onTap: onTap,
      pressedScale: 0.985,
      child: AnimatedOpacity(
        duration: QingyaMotion.duration(context, QingyaMotion.fast),
        opacity: dimmed ? 0.38 : 1.0,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.fast),
          decoration: BoxDecoration(
            color: selected
                ? c.selectSurface
                : (hovered
                    ? c.surfaceSubtle.withValues(alpha: 0.72)
                    : Colors.transparent),
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            border: selected ? Border.all(color: c.selectBorder) : null,
            boxShadow: selected ? c.selectedShadow : null,
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            child: InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              hoverColor: c.surfaceSubtle.withValues(alpha: 0.72),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final compact = constraints.maxWidth < 420;
                    final barColor = dotColor ??
                        (selected
                            ? c.primary
                            : c.textSecondary.withValues(alpha: 0.72));
                    final nameStyle = monoName
                        ? qingyaMonoStyle(
                            size: 12,
                            weight: selected ? FontWeight.w600 : FontWeight.w500,
                            color: c.textPrimary,
                            tabular: false,
                            height: 1.3,
                          )
                        : TextStyle(
                            fontSize: 12.5,
                            fontWeight:
                                selected ? FontWeight.w600 : FontWeight.w500,
                            color: c.textPrimary,
                            height: 1.3,
                          );

                    final progressBar = QingyaProgressBar(
                      value: barRatio,
                      color: barColor,
                      trackColor: c.surfaceSubtle.withValues(
                        alpha: c.isDark ? 0.85 : 1.0,
                      ),
                      height: 3,
                      borderRadius: BorderRadius.circular(2),
                    );

                  if (compact) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (agentSlug != null) ...[
                              Padding(
                                padding: const EdgeInsets.only(top: 1),
                                child: AgentIcon(agent: agentSlug!, size: 15),
                              ),
                              const SizedBox(width: 7),
                            ] else if (modelName != null) ...[
                              Padding(
                                padding: const EdgeInsets.only(top: 1),
                                child: ModelIcon(
                                  model: modelName!,
                                  size: 15,
                                  fallbackColor: dotColor,
                                ),
                              ),
                              const SizedBox(width: 7),
                            ] else if (dotColor != null) ...[
                              Padding(
                                padding: const EdgeInsets.only(top: 5),
                                child: Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: dotColor,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    name,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: nameStyle,
                                  ),
                                  if (subtitle != null &&
                                      subtitle!.isNotEmpty) ...[
                                    const SizedBox(height: 1),
                                    Text(
                                      subtitle!,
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
                            const SizedBox(width: 10),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  valueText,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: valueColor,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  shareText,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: c.textTertiary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        progressBar,
                      ],
                    );
                  }

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          if (agentSlug != null) ...[
                            AgentIcon(agent: agentSlug!, size: 15),
                            const SizedBox(width: 7),
                          ] else if (modelName != null) ...[
                            ModelIcon(
                              model: modelName!,
                              size: 15,
                              fallbackColor: dotColor,
                            ),
                            const SizedBox(width: 7),
                          ] else if (dotColor != null) ...[
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: dotColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 8),
                          ],
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: nameStyle,
                                  ),
                                ),
                                if (subtitle != null &&
                                    subtitle!.isNotEmpty) ...[
                                  const SizedBox(width: 6),
                                  Text(
                                    subtitle!,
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
                          const SizedBox(width: 12),
                          Text(
                            valueText,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: valueColor,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          SizedBox(
                            width: 48,
                            child: Text(
                              shareText,
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: c.textTertiary,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      progressBar,
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
      ),
    );
    if (onHover == null) return rowContent;
    return MouseRegion(
      onEnter: (_) => onHover!(true),
      onExit: (_) => onHover!(false),
      child: rowContent,
    );
  }
}
