import 'package:flutter/material.dart';
import 'package:syncfusion_flutter_charts/charts.dart';

import '../../../theme/qingya_theme.dart';

class DonutSlice {
  const DonutSlice({
    required this.key,
    required this.label,
    required this.value,
    required this.color,
    required this.formattedValue,
    this.subtitle,
  });

  final String key;
  final String label;
  final double value;
  final Color color;
  final String formattedValue;
  final String? subtitle;
}

/// Syncfusion 交互式圆角环图：
/// - 胶囊圆角分片 + 点击/悬停图例双向联动弹出（Explode）
/// - 圆心动态数据标注 + 右侧带占比微条的交互图例
class DonutDistributionChart extends StatefulWidget {
  const DonutDistributionChart({
    super.key,
    required this.slices,
    required this.centerTitle,
    required this.centerValue,
    this.size = 152,
    this.showLegend = true,
    this.emptyText = '暂无分布数据',
  });

  final List<DonutSlice> slices;
  final String centerTitle;
  final String centerValue;
  final double size;
  final bool showLegend;
  final String emptyText;

  @override
  State<DonutDistributionChart> createState() => _DonutDistributionChartState();
}

class _DonutDistributionChartState extends State<DonutDistributionChart> {
  int _activeIndex = -1;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final nonZero = widget.slices.where((s) => s.value > 0).toList();
    final total = nonZero.fold<double>(0, (sum, s) => sum + s.value);

    if (nonZero.isEmpty || total <= 0) {
      return SizedBox(
        height: widget.size,
        child: Center(
          child: Text(
            widget.emptyText,
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ),
      );
    }

    final activeIdx =
        (_activeIndex >= 0 && _activeIndex < nonZero.length) ? _activeIndex : -1;
    final active = activeIdx >= 0 ? nonZero[activeIdx] : null;
    final centerPrimary = active != null
        ? '${(active.value / total * 100).toStringAsFixed(0)}%'
        : widget.centerValue;
    final centerSub = active != null ? active.label : widget.centerTitle;

    final chart = SizedBox(
      width: widget.size,
      height: widget.size,
      child: SfCircularChart(
        margin: EdgeInsets.zero,
        annotations: <CircularChartAnnotation>[
          CircularChartAnnotation(
            widget: SizedBox(
              width: widget.size * 0.52,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 160),
                    child: Text(
                      centerPrimary,
                      key: ValueKey(centerPrimary),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: widget.size >= 150 ? 19 : 16,
                        fontWeight: FontWeight.w800,
                        color: active?.color ?? c.textPrimary,
                        fontFeatures: kTabularFigures,
                        height: 1.1,
                      ),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    centerSub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 10.5,
                      color: c.textTertiary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
        series: <CircularSeries<DonutSlice, String>>[
          DoughnutSeries<DonutSlice, String>(
            dataSource: nonZero,
            xValueMapper: (s, _) => s.label,
            yValueMapper: (s, _) => s.value,
            pointColorMapper: (s, _) => s.color,
            radius: '92%',
            innerRadius: '68%',
            startAngle: 0,
            endAngle: 360,
            cornerStyle: nonZero.length > 1
                ? CornerStyle.bothCurve
                : CornerStyle.bothFlat,
            strokeColor: c.card,
            strokeWidth: nonZero.length > 1 ? 2.5 : 0,
            explode: true,
            explodeOffset: '7%',
            explodeIndex: activeIdx >= 0 ? activeIdx : null,
            animationDuration: 520,
            onPointTap: (ChartPointDetails details) {
              final idx = details.pointIndex ?? -1;
              setState(() => _activeIndex = _activeIndex == idx ? -1 : idx);
            },
          ),
        ],
      ),
    );

    if (!widget.showLegend) return Center(child: chart);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        chart,
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < nonZero.length; i++) ...[
                if (i > 0) const SizedBox(height: 6),
                _LegendRow(
                  slice: nonZero[i],
                  ratio: nonZero[i].value / total,
                  active: i == activeIdx,
                  onHover: (inside) =>
                      setState(() => _activeIndex = inside ? i : -1),
                  onTap: () => setState(
                    () => _activeIndex = _activeIndex == i ? -1 : i,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _LegendRow extends StatelessWidget {
  const _LegendRow({
    required this.slice,
    required this.ratio,
    required this.active,
    required this.onHover,
    required this.onTap,
  });

  final DonutSlice slice;
  final double ratio;
  final bool active;
  final ValueChanged<bool> onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final pct = (ratio * 100).round();

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHover(true),
      onExit: (_) => onHover(false),
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: active
                ? slice.color.withValues(alpha: c.isDark ? 0.16 : 0.10)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: slice.color,
                      borderRadius: BorderRadius.circular(2.5),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      slice.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                        color: active ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    slice.formattedValue,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  const SizedBox(width: 5),
                  SizedBox(
                    width: 30,
                    child: Text(
                      '$pct%',
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: active ? slice.color : c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: ratio.clamp(0.02, 1.0),
                  minHeight: 2.5,
                  backgroundColor: c.surfaceSubtle,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    active ? slice.color : slice.color.withValues(alpha: 0.55),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
