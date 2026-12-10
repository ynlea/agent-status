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

/// 周期异动对比卡（轻芽中轴对称蝴蝶图）：
/// - 宽屏以中央发丝虚线为 0 基准线：左侧「← 回落最多」向左生长，右侧「增长最多 →」向右生长
/// - 窄屏自动收拢为上下两栏单向精修条，保持等宽数字与轻盈低饱和色阶
class MoversComparisonCard extends StatelessWidget {
  const MoversComparisonCard({
    super.key,
    required this.current,
    required this.previous,
    required this.groupBy,
    this.groupControl,
    this.onTapKey,
  });

  final UsageBreakdown? current;
  final UsageBreakdown? previous;
  final String groupBy;
  final Widget? groupControl;
  final void Function(String key)? onTapKey;

  String _formatName(String raw) {
    final k = raw.trim();
    if (k.isEmpty) return '未命名';
    if (groupBy == 'agent') return agentDisplayName(k);
    if (groupBy == 'project') {
      final parts = k.split('\x1f');
      final p = (parts.length > 1 ? parts[1] : k).replaceAll('\\', '/');
      final segs = p.split('/').where((e) => e.isNotEmpty).toList();
      return segs.isEmpty ? p : segs.last;
    }
    if (groupBy == 'session') {
      final parts = k.split('\x1f');
      return parts.isNotEmpty ? parts.last : k;
    }
    return k;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final currMap = <String, int>{
      for (final g in current?.groups ?? const <UsageBreakdownGroup>[])
        if (g.key.trim().isNotEmpty) g.key: g.metrics.realUsage,
    };
    final prevMap = <String, int>{
      for (final g in previous?.groups ?? const <UsageBreakdownGroup>[])
        if (g.key.trim().isNotEmpty) g.key: g.metrics.realUsage,
    };

    final allKeys = <String>{...currMap.keys, ...prevMap.keys};
    final risers = <({String key, int curr, int prev, int delta})>[];
    final fallers = <({String key, int curr, int prev, int delta})>[];

    for (final key in allKeys) {
      final cv = currMap[key] ?? 0;
      final pv = prevMap[key] ?? 0;
      final delta = cv - pv;
      if (delta > 0) {
        risers.add((key: key, curr: cv, prev: pv, delta: delta));
      } else if (delta < 0) {
        fallers.add((key: key, curr: cv, prev: pv, delta: delta));
      }
    }

    risers.sort((a, b) => b.delta.compareTo(a.delta));
    fallers.sort((a, b) => a.delta.compareTo(b.delta));

    final topRisers = risers.take(5).toList();
    final topFallers = fallers.take(5).toList();
    final maxAbsDelta = math.max(
      1,
      [
        ...topRisers.map((e) => e.delta.abs()),
        ...topFallers.map((e) => e.delta.abs()),
      ].fold<int>(0, math.max),
    );

    Widget buildColumn({
      required String heading,
      required List<({String key, int curr, int prev, int delta})> items,
      required Color toneColor,
      required String emptyText,
      required bool compact,
      required bool mirrored,
    }) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, right: 4, bottom: 8),
            child: Row(
              mainAxisAlignment:
                  mirrored ? MainAxisAlignment.end : MainAxisAlignment.start,
              children: [
                if (mirrored) ...[
                  Icon(
                    Icons.arrow_back_rounded,
                    size: 13,
                    color: toneColor.withValues(alpha: 0.85),
                  ),
                  const SizedBox(width: 4),
                ],
                Text(
                  heading,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: toneColor,
                  ),
                ),
                if (!mirrored) ...[
                  const SizedBox(width: 4),
                  Icon(
                    Icons.arrow_forward_rounded,
                    size: 13,
                    color: toneColor.withValues(alpha: 0.85),
                  ),
                ],
              ],
            ),
          ),
          if (items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 4),
              child: Text(
                emptyText,
                textAlign: mirrored ? TextAlign.right : TextAlign.left,
                style: TextStyle(fontSize: 12.5, color: c.textTertiary),
              ),
            )
          else
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(height: 5),
              _MoverRow(
                name: _formatName(items[i].key),
                agentSlug: groupBy == 'agent' ? items[i].key : null,
                modelName: groupBy == 'model' ? items[i].key : null,
                currText: formatTokens(items[i].curr, empty: '0'),
                deltaText:
                    '${items[i].delta > 0 ? '+' : '-'}${formatTokens(items[i].delta.abs(), empty: '0')}',
                pctText: items[i].prev > 0
                    ? '${items[i].delta > 0 ? '+' : ''}${((items[i].delta / items[i].prev) * 100).round()}%'
                    : '新增',
                barRatio: (items[i].delta.abs() / maxAbsDelta).clamp(0.06, 1.0),
                toneColor: toneColor,
                compact: compact,
                mirrored: mirrored,
                monoName: groupBy == 'model',
                onTap: onTapKey == null ? null : () => onTapKey!(items[i].key),
              ),
            ],
        ],
      );
    }

    return DashboardCard(
      title: '周期异动',
      subtitle: previous == null
          ? '当前时间范围无上期基线'
          : '中轴为 0 基准线 · 向右为本期增量，向左为较上期回落',
      trailing: groupControl,
      child: previous == null
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: Text(
                  '切换至今日、近 24 小时、近 7 天或近 30 天即可查看周期变化',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                ),
              ),
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                final sideBySide = constraints.maxWidth >= 680;
                if (!sideBySide) {
                  final compactRow = constraints.maxWidth < 440;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      buildColumn(
                        heading: '增长最多',
                        items: topRisers,
                        toneColor: c.trendUp,
                        emptyText: '本期无明显增长项',
                        compact: compactRow,
                        mirrored: false,
                      ),
                      const SizedBox(height: 16),
                      Divider(height: 1, color: c.divider),
                      const SizedBox(height: 14),
                      buildColumn(
                        heading: '回落最多',
                        items: topFallers,
                        toneColor: c.trendDown,
                        emptyText: '本期无明显回落项',
                        compact: compactRow,
                        mirrored: false,
                      ),
                    ],
                  );
                }

                final colCompact = ((constraints.maxWidth - 41) / 2) < 380;
                return IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: buildColumn(
                          heading: '回落最多',
                          items: topFallers,
                          toneColor: c.trendDown,
                          emptyText: '本期无明显回落项',
                          compact: colCompact,
                          mirrored: true,
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: _DashedZeroAxis(color: c.divider),
                      ),
                      Expanded(
                        child: buildColumn(
                          heading: '增长最多',
                          items: topRisers,
                          toneColor: c.trendUp,
                          emptyText: '本期无明显增长项',
                          compact: colCompact,
                          mirrored: false,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}

class _DashedZeroAxis extends StatelessWidget {
  const _DashedZeroAxis({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 1.5,
      child: CustomPaint(painter: _DashedVerticalPainter(color: color)),
    );
  }
}

class _DashedVerticalPainter extends CustomPainter {
  const _DashedVerticalPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.0;
    final x = size.width * 0.5;
    var y = 0.0;
    while (y < size.height) {
      final next = math.min(y + 3.5, size.height);
      canvas.drawLine(Offset(x, y), Offset(x, next), paint);
      y += 7.0;
    }
  }

  @override
  bool shouldRepaint(covariant _DashedVerticalPainter oldDelegate) =>
      oldDelegate.color != color;
}

class _MoverRow extends StatelessWidget {
  const _MoverRow({
    required this.name,
    this.agentSlug,
    this.modelName,
    required this.currText,
    required this.deltaText,
    required this.pctText,
    required this.barRatio,
    required this.toneColor,
    required this.compact,
    this.mirrored = false,
    this.monoName = false,
    this.onTap,
  });

  final String name;
  final String? agentSlug;
  final String? modelName;
  final String currText;
  final String deltaText;
  final String pctText;
  final double barRatio;
  final Color toneColor;
  final bool compact;
  final bool mirrored;
  final bool monoName;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final nameStyle = monoName
        ? qingyaMonoStyle(
            size: 12,
            weight: FontWeight.w500,
            color: c.textPrimary,
            tabular: false,
            height: 1.3,
          )
        : TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: c.textPrimary,
            height: 1.3,
          );

    // 双向蝴蝶渐变进度轨：mirrored=true 时贴右侧中轴向左生长，false 时贴左侧中轴向右生长。
    final butterflyBar = Container(
      height: 5.5,
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.85 : 1.0),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      clipBehavior: Clip.antiAlias,
      child: Align(
        alignment: mirrored ? Alignment.centerRight : Alignment.centerLeft,
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(end: barRatio.clamp(0.06, 1.0)),
          duration: QingyaMotion.duration(context, QingyaMotion.standard),
          curve: QingyaMotion.enterCurve,
          builder: (context, factor, _) {
            return FractionallySizedBox(
              widthFactor: factor,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  gradient: LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    colors: mirrored
                        ? [
                            toneColor.withValues(alpha: 0.92),
                            toneColor.withValues(alpha: 0.42),
                          ]
                        : [
                            toneColor.withValues(alpha: 0.42),
                            toneColor.withValues(alpha: 0.92),
                          ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );

    final iconWidget = agentSlug != null
        ? AgentIcon(agent: agentSlug!, size: 14)
        : (modelName != null ? ModelIcon(model: modelName!, size: 14) : null);

    Widget buildHeaderRow() {
      if (compact) {
        final nameCell = Expanded(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: mirrored ? TextAlign.right : TextAlign.left,
            style: nameStyle,
          ),
        );
        final deltaCell = Text(
          '$deltaText ($pctText)',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: toneColor,
            fontFeatures: kTabularFigures,
          ),
        );
        return Row(
          children: mirrored
              ? [
                  deltaCell,
                  const SizedBox(width: 8),
                  nameCell,
                  if (iconWidget != null) ...[
                    const SizedBox(width: 6),
                    iconWidget,
                  ],
                ]
              : [
                  if (iconWidget != null) ...[
                    iconWidget,
                    const SizedBox(width: 6),
                  ],
                  nameCell,
                  const SizedBox(width: 8),
                  deltaCell,
                ],
        );
      }

      final nameGroup = Expanded(
        child: Row(
          mainAxisAlignment:
              mirrored ? MainAxisAlignment.end : MainAxisAlignment.start,
          children: mirrored
              ? [
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: nameStyle,
                    ),
                  ),
                  if (iconWidget != null) ...[
                    const SizedBox(width: 7),
                    iconWidget,
                  ],
                ]
              : [
                  if (iconWidget != null) ...[
                    iconWidget,
                    const SizedBox(width: 7),
                  ],
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: nameStyle,
                    ),
                  ),
                ],
        ),
      );

      final metricsGroup = Row(
        mainAxisSize: MainAxisSize.min,
        children: mirrored
            ? [
                Text(
                  pctText,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  deltaText,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: toneColor,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  currText,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ]
            : [
                Text(
                  currText,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  deltaText,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: toneColor,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  pctText,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
      );

      return Row(
        children: mirrored
            ? [metricsGroup, const SizedBox(width: 10), nameGroup]
            : [nameGroup, const SizedBox(width: 10), metricsGroup],
      );
    }

    return QingyaTapScale(
      onTap: onTap,
      pressedScale: 0.985,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          hoverColor: c.surfaceSubtle.withValues(alpha: 0.7),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6.5),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                buildHeaderRow(),
                const SizedBox(height: 5.5),
                butterflyBar,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
