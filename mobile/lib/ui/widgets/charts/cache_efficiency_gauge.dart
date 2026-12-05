import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:syncfusion_flutter_gauges/gauges.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// Syncfusion 250° 径向缓存效率仪表盘 + 缓存命中/写入/新增输入比例分解。
class CacheEfficiencyGaugeCard extends StatelessWidget {
  const CacheEfficiencyGaugeCard({
    super.key,
    required this.metrics,
    this.expandHeight = false,
  });

  final UsageMetrics metrics;
  final bool expandHeight;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final rate = (metrics.cacheHitRate ?? 0.0).clamp(0.0, 1.0);
    final pct = rate * 100.0;
    final hasRate = metrics.cacheHitRate != null;

    final Color gaugeColor;
    final Color gaugeLight;
    final String tierLabel;
    if (!hasRate) {
      gaugeColor = c.idle;
      gaugeLight = c.idle.withValues(alpha: 0.55);
      tierLabel = '暂无缓存数据';
    } else if (rate >= 0.8) {
      gaugeColor = c.done;
      gaugeLight = Color.lerp(c.done, const Color(0xFF7CE8A0), 0.38)!;
      tierLabel = '缓存效率优秀';
    } else if (rate >= 0.5) {
      gaugeColor = c.working;
      gaugeLight = Color.lerp(c.working, const Color(0xFFFFD479), 0.35)!;
      tierLabel = '缓存效率良好';
    } else {
      gaugeColor = c.primary;
      gaugeLight = Color.lerp(c.primary, const Color(0xFFFFA590), 0.35)!;
      tierLabel = '缓存命中偏低';
    }

    final totalInputSide = math.max(
      1,
      metrics.cacheHitTokens + metrics.cacheWriteTokens + metrics.inputTokens,
    );

    final gaugeWidget = SfRadialGauge(
      enableLoadingAnimation: true,
      animationDuration: 720,
      axes: <RadialAxis>[
        RadialAxis(
          minimum: 0,
          maximum: 100,
          startAngle: 145,
          endAngle: 35,
          showLabels: false,
          showTicks: true,
          interval: 20,
          minorTicksPerInterval: 3,
          ticksPosition: ElementsPosition.outside,
          tickOffset: 4,
          majorTickStyle: MajorTickStyle(
            length: 5,
            thickness: 1.3,
            color: c.textTertiary.withValues(alpha: 0.45),
          ),
          minorTickStyle: MinorTickStyle(
            length: 2.5,
            thickness: 1,
            color: c.divider,
          ),
          axisLineStyle: AxisLineStyle(
            thickness: 0.16,
            thicknessUnit: GaugeSizeUnit.factor,
            cornerStyle: CornerStyle.bothCurve,
            color: c.surfaceSubtle,
          ),
          pointers: <GaugePointer>[
            if (hasRate && pct > 0)
              RangePointer(
                value: pct,
                width: 0.16,
                sizeUnit: GaugeSizeUnit.factor,
                cornerStyle: CornerStyle.bothCurve,
                enableAnimation: true,
                animationDuration: 720,
                animationType: AnimationType.easeOutBack,
                gradient: SweepGradient(
                  colors: [
                    gaugeColor.withValues(alpha: 0.65),
                    gaugeColor,
                    gaugeLight,
                  ],
                  stops: const [0.0, 0.68, 1.0],
                ),
              ),
            if (hasRate && pct > 1)
              MarkerPointer(
                value: pct,
                markerType: MarkerType.circle,
                color: c.card,
                borderColor: gaugeColor,
                borderWidth: 3,
                markerWidth: 14,
                markerHeight: 14,
                enableAnimation: true,
                animationDuration: 720,
                animationType: AnimationType.easeOutBack,
              ),
          ],
          annotations: <GaugeAnnotation>[
            GaugeAnnotation(
              positionFactor: 0.1,
              angle: 90,
              widget: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    hasRate ? '${pct.toStringAsFixed(1)}%' : '—',
                    style: TextStyle(
                      fontSize: 27,
                      fontWeight: FontWeight.w800,
                      color: c.textPrimary,
                      letterSpacing: -0.5,
                      fontFeatures: kTabularFigures,
                      height: 1.08,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: gaugeColor.withValues(alpha: c.isDark ? 0.18 : 0.13),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      tierLabel,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: gaugeColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );

    return DashboardCard(
      title: '缓存效率',
      subtitle: '命中占比越高，上下文成本越低',
      expandChild: expandHeight,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: expandHeight ? MainAxisSize.max : MainAxisSize.min,
        children: [
          if (expandHeight)
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 196, maxWidth: 210),
                  child: gaugeWidget,
                ),
              ),
            )
          else
            SizedBox(height: 176, child: Center(child: SizedBox(width: 196, child: gaugeWidget))),
          Divider(height: 1, color: c.divider),
          const SizedBox(height: 12),
          _GaugeStatRow(
            color: c.done,
            label: '缓存命中',
            value: formatTokens(metrics.cacheHitTokens, empty: '0'),
            ratio: metrics.cacheHitTokens / totalInputSide,
          ),
          const SizedBox(height: 9),
          _GaugeStatRow(
            color: c.agentPi,
            label: '缓存写入',
            value: formatTokens(metrics.cacheWriteTokens, empty: '0'),
            ratio: metrics.cacheWriteTokens / totalInputSide,
          ),
          const SizedBox(height: 9),
          _GaugeStatRow(
            color: c.primary,
            label: '新增输入',
            value: formatTokens(metrics.inputTokens, empty: '0'),
            ratio: metrics.inputTokens / totalInputSide,
          ),
        ],
      ),
    );
  }
}

class _GaugeStatRow extends StatelessWidget {
  const _GaugeStatRow({
    required this.color,
    required this.label,
    required this.value,
    required this.ratio,
  });

  final Color color;
  final String label;
  final String value;
  final double ratio;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final pct = (ratio * 100).round();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 7),
            Text(
              label,
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
            const Spacer(),
            Text(
              value,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
                fontFeatures: kTabularFigures,
              ),
            ),
            const SizedBox(width: 6),
            SizedBox(
              width: 32,
              child: Text(
                '$pct%',
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: 10.5,
                  color: c.textTertiary,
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
            value: ratio.clamp(0.0, 1.0),
            minHeight: 3.5,
            backgroundColor: c.surfaceSubtle,
            valueColor: AlwaysStoppedAnimation<Color>(color),
          ),
        ),
      ],
    );
  }
}
