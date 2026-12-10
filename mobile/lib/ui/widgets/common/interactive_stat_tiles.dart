import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:motor/motor.dart';

import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../empty_state.dart';
import 'glass_surface.dart';
import 'skeleton.dart';

/// 同步微滚动数字：数值变化时轻盈竖向滑动过渡，严格保持等宽数字对齐不抖动。
class QingyaRollingText extends StatelessWidget {
  const QingyaRollingText({
    super.key,
    required this.text,
    required this.style,
    this.textAlign,
  });

  final String text;
  final TextStyle style;
  final TextAlign? textAlign;

  @override
  Widget build(BuildContext context) {
    final tabularStyle = style.fontFeatures == null
        ? style.copyWith(fontFeatures: kTabularFigures)
        : style;

    if (QingyaMotion.isReduced(context)) {
      return Text(
        text,
        maxLines: 1,
        textAlign: textAlign,
        style: tabularStyle,
      );
    }

    final align = switch (textAlign) {
      TextAlign.right || TextAlign.end => Alignment.centerRight,
      TextAlign.center => Alignment.center,
      _ => Alignment.centerLeft,
    };

    return ClipRect(
      child: AnimatedSwitcher(
        duration: QingyaMotion.standard,
        switchInCurve: QingyaMotion.enterCurve,
        switchOutCurve: QingyaMotion.exitCurve,
        layoutBuilder: (currentChild, previousChildren) {
          return Stack(
            alignment: align,
            children: [
              ...previousChildren,
              if (currentChild != null) currentChild,
            ],
          );
        },
        transitionBuilder: (child, animation) {
          final isIncoming = child.key == ValueKey(text);
          final offset = Tween<Offset>(
            begin: Offset(0, isIncoming ? 0.30 : -0.30),
            end: Offset.zero,
          ).animate(animation);
          return FadeTransition(
            opacity: animation,
            child: SlideTransition(position: offset, child: child),
          );
        },
        child: Text(
          text,
          key: ValueKey(text),
          maxLines: 1,
          textAlign: textAlign,
          style: tabularStyle,
        ),
      ),
    );
  }
}

/// 零外部库开销的纯矢量光滑迷你折线（借鉴 oh-my-cpa DashboardTrendChart）：
/// - 单调平滑贝塞尔曲线 + 顶部柔色填充渐变
/// - 支持桌面悬停与移动端按压游标读数，边缘自动防裁切
class QingyaSparkline extends StatefulWidget {
  const QingyaSparkline({
    super.key,
    required this.values,
    this.labels = const [],
    this.color,
    this.height = 34,
    this.valueFormatter,
  });

  final List<double> values;
  final List<String> labels;
  final Color? color;
  final double height;
  final String Function(double value)? valueFormatter;

  @override
  State<QingyaSparkline> createState() => _QingyaSparklineState();
}

class _QingyaSparklineState extends State<QingyaSparkline> {
  int? _activeIdx;

  void _updateIndex(double localX, double width) {
    final n = widget.values.length;
    if (n <= 0 || width <= 0) return;
    final idx = n == 1
        ? 0
        : ((localX / width).clamp(0.0, 1.0) * (n - 1)).round().clamp(0, n - 1);
    if (idx != _activeIdx) {
      setState(() => _activeIdx = idx);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final reducedMotion = QingyaMotion.isReduced(context);
    final strokeColor = widget.color ?? c.primary;
    final hasData =
        widget.values.isNotEmpty && widget.values.any((v) => v > 0);

    return SizedBox(
      height: widget.height,
      width: double.infinity,
      child: !hasData
          ? Align(
              alignment: Alignment.bottomCenter,
              child: Container(
                height: 1.2,
                decoration: BoxDecoration(
                  color: c.divider,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                final w = constraints.maxWidth;
                final idx = _activeIdx != null &&
                        _activeIdx! >= 0 &&
                        _activeIdx! < widget.values.length
                    ? _activeIdx
                    : null;
                final activeVal = idx != null ? widget.values[idx] : null;
                final activeLabel = idx != null && idx < widget.labels.length
                    ? widget.labels[idx]
                    : null;

                return MouseRegion(
                  onHover: (e) => _updateIndex(e.localPosition.dx, w),
                  onExit: (_) => setState(() => _activeIdx = null),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (d) => _updateIndex(d.localPosition.dx, w),
                    onTapUp: (_) => setState(() => _activeIdx = null),
                    onTapCancel: () => setState(() => _activeIdx = null),
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fill(
                          child: reducedMotion
                              ? CustomPaint(
                                  painter: _SparklinePainter(
                                    values: widget.values,
                                    color: strokeColor,
                                    trackColor: c.divider,
                                    activeIndex: idx,
                                    dotRingColor: c.card,
                                    reveal: 1.0,
                                  ),
                                )
                              : SingleMotionBuilder(
                                  motion: QingyaMotion.springSmooth,
                                  from: 0.0,
                                  value: 1.0,
                                  active: !reducedMotion,
                                  builder: (context, reveal, _) {
                                    return CustomPaint(
                                      painter: _SparklinePainter(
                                        values: widget.values,
                                        color: strokeColor,
                                        trackColor: c.divider,
                                        activeIndex: idx,
                                        dotRingColor: c.card,
                                        reveal: reveal.clamp(0.0, 1.0),
                                      ),
                                    );
                                  },
                                ),
                        ),
                        if (idx != null && activeVal != null)
                          Positioned(
                            top: -22,
                            left: ((widget.values.length <= 1
                                        ? w * 0.5
                                        : (idx / (widget.values.length - 1)) *
                                            w) -
                                    44)
                                .clamp(0.0, math.max(0.0, w - 88)),
                            child: IgnorePointer(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2.5,
                                ),
                                decoration: BoxDecoration(
                                  color: c.isDark ? c.cardElevated : c.textPrimary,
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.xs),
                                  border: c.isDark
                                      ? Border.all(color: c.hairline)
                                      : null,
                                ),
                                child: Text(
                                  [
                                    if (activeLabel != null &&
                                        activeLabel.isNotEmpty)
                                      activeLabel,
                                    widget.valueFormatter != null
                                        ? widget.valueFormatter!(activeVal)
                                        : activeVal.toStringAsFixed(0),
                                  ].join(' · '),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    color: c.isDark ? c.textPrimary : c.card,
                                    fontFeatures: kTabularFigures,
                                    height: 1.15,
                                  ),
                                ),
                              ),
                            ),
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

class _SparklinePainter extends CustomPainter {
  const _SparklinePainter({
    required this.values,
    required this.color,
    required this.trackColor,
    required this.activeIndex,
    required this.dotRingColor,
    required this.reveal,
  });

  final List<double> values;
  final Color color;
  final Color trackColor;
  final int? activeIndex;
  final Color dotRingColor;
  final double reveal;

  @override
  void paint(Canvas canvas, Size size) {
    final n = values.length;
    if (n == 0 || size.width <= 0 || size.height <= 0) return;

    final maxV = values.reduce(math.max);
    final ceiling = maxV <= 0 ? 1.0 : maxV * 1.12;
    const topPad = 3.0;
    const bottomPad = 2.0;
    final plotH = math.max(1.0, size.height - topPad - bottomPad);

    final pts = <Offset>[];
    for (var i = 0; i < n; i++) {
      final x = n == 1 ? size.width * 0.5 : (i / (n - 1)) * size.width;
      final norm = (values[i] / ceiling).clamp(0.0, 1.0);
      final y = topPad + plotH * (1.0 - norm);
      pts.add(Offset(x, y));
    }

    final linePath = Path()..moveTo(pts.first.dx, pts.first.dy);
    if (pts.length == 1) {
      linePath.lineTo(size.width, pts.first.dy);
    } else {
      for (var i = 0; i < pts.length - 1; i++) {
        final p0 = pts[i];
        final p1 = pts[i + 1];
        final midX = (p0.dx + p1.dx) / 2;
        linePath.cubicTo(midX, p0.dy, midX, p1.dy, p1.dx, p1.dy);
      }
    }

    // 底部轻盈渐变填充
    final fillPath = Path.from(linePath)
      ..lineTo(pts.last.dx, size.height)
      ..lineTo(pts.first.dx, size.height)
      ..close();

    final clippedReveal = reveal < 0.999;
    if (clippedReveal) {
      canvas.save();
      canvas.clipRect(
        Rect.fromLTWH(0, 0, size.width * reveal.clamp(0.0, 1.0), size.height),
      );
    }

    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color.withValues(alpha: 0.22),
          color.withValues(alpha: 0.02),
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
    canvas.drawPath(fillPath, fillPaint);

    // 贴底基线：零值段用淡灰发丝呈现，仅对活跃非零段点亮主题色笔触，避免长时间零值染亮整条底边。
    final basePaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    canvas.drawLine(
      Offset(0, size.height - bottomPad),
      Offset(size.width, size.height - bottomPad),
      basePaint,
    );

    final strokePaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    if (pts.length == 1) {
      canvas.drawPath(linePath, strokePaint);
    } else {
      for (var i = 0; i < pts.length - 1; i++) {
        if (values[i] <= 0 && values[i + 1] <= 0) continue;
        final p0 = pts[i];
        final p1 = pts[i + 1];
        final midX = (p0.dx + p1.dx) / 2;
        final seg = Path()
          ..moveTo(p0.dx, p0.dy)
          ..cubicTo(midX, p0.dy, midX, p1.dy, p1.dx, p1.dy);
        canvas.drawPath(seg, strokePaint);
      }
    }

    if (clippedReveal) {
      canvas.restore();
    }

    if (activeIndex != null && activeIndex! < pts.length) {
      final pt = pts[activeIndex!];
      final guidePaint = Paint()
        ..color = color.withValues(alpha: 0.28)
        ..strokeWidth = 1.0;
      canvas.drawLine(
        Offset(pt.dx, 0),
        Offset(pt.dx, size.height),
        guidePaint,
      );
      canvas.drawCircle(pt, 4.0, Paint()..color = dotRingColor);
      canvas.drawCircle(pt, 2.8, Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(covariant _SparklinePainter oldDelegate) {
    return oldDelegate.values != values ||
        oldDelegate.color != color ||
        oldDelegate.activeIndex != activeIndex ||
        oldDelegate.reveal != reveal;
  }
}

/// 单个可联动核心指标卡数据（参考 oh-my-cpa StatTiles）。
class InteractiveStatTileData<T> {
  const InteractiveStatTileData({
    required this.id,
    required this.label,
    required this.value,
    this.deltaText,
    this.deltaTrend = 0,
    this.subtext,
    this.badge,
    this.badgeColor,
    this.accent,
    this.valueColor,
    this.sparkline,
    this.sparklineLabels = const [],
    this.sparklineFormatter,
    this.onTap,
  });

  final T id;
  final String label;
  final String value;

  /// 较上周期环比（如 `+18%` / `-6%`），内嵌于主数字基线右侧。
  final String? deltaText;

  /// `> 0` 增长，`< 0` 回落，`0` 中性。
  final int deltaTrend;
  final String? subtext;
  final String? badge;
  final Color? badgeColor;
  final Color? accent;
  final Color? valueColor;
  final List<double>? sparkline;
  final List<String> sparklineLabels;
  final String Function(double value)? sparklineFormatter;
  final VoidCallback? onTap;
}

/// 联动指标卡组：
/// - 同一行所有卡片锁定统一数字基线、统一副说明高度与统一固定高度
/// - 支持点选联动（选中卡轻抬起并呈现底部实色细条，驱动下方主轴切换）
/// - 支持可选双指标叠加（点击角标将第二个指标叠入右辅轴，底部以虚线色条区分）
/// - 可选在底部渲染迷你趋势折线
class InteractiveStatTiles<T> extends StatelessWidget {
  const InteractiveStatTiles({
    super.key,
    required this.tiles,
    this.selectedId,
    this.secondaryId,
    this.onSelect,
    this.onToggleSecondary,
  });

  final List<InteractiveStatTileData<T>> tiles;
  final T? selectedId;
  final T? secondaryId;
  final ValueChanged<T>? onSelect;
  final ValueChanged<T>? onToggleSecondary;

  @override
  Widget build(BuildContext context) {
    final hasAnySparkline = tiles.any((t) => t.sparkline != null);
    final hasAnySubtext =
        tiles.any((t) => t.subtext != null && t.subtext!.isNotEmpty);

    return LayoutBuilder(
      builder: (context, constraints) {
        final availW = constraints.maxWidth;
        final horizontal = availW >= 620 || tiles.length <= 2;
        final spacious = availW >= 1500;
        final rowHeight = hasAnySparkline
            ? (spacious ? 148.0 : (horizontal ? 138.0 : 130.0))
            : (hasAnySubtext
                ? (spacious ? 122.0 : (horizontal ? 114.0 : 106.0))
                : (spacious ? 104.0 : (horizontal ? 96.0 : 92.0)));

        Widget buildTile(InteractiveStatTileData<T> tile) {
          final isSelectable = onSelect != null || tile.onTap != null;
          final isSelected = selectedId != null && selectedId == tile.id;
          final isSecondary =
              secondaryId != null && secondaryId == tile.id && !isSelected;
          final isDimmed = selectedId != null && !isSelected && !isSecondary;

          return _StatTileCard(
            tile: tile,
            selectable: isSelectable,
            selected: isSelected,
            secondary: isSecondary,
            dimmed: isDimmed,
            showSecondaryControl: onToggleSecondary != null,
            reserveSubtext: hasAnySubtext,
            reserveSparkline: hasAnySparkline,
            compact: !horizontal || availW < 760,
            spacious: spacious,
            onTap: () {
              tile.onTap?.call();
              onSelect?.call(tile.id);
            },
            onToggleSecondary: onToggleSecondary == null
                ? null
                : () => onToggleSecondary!(tile.id),
          );
        }

        if (horizontal) {
          return SizedBox(
            height: rowHeight,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < tiles.length; i++) ...[
                  if (i > 0) SizedBox(width: spacious ? 16 : 12),
                  Expanded(child: buildTile(tiles[i])),
                ],
              ],
            ),
          );
        }

        final rows = <Widget>[];
        for (var i = 0; i < tiles.length; i += 2) {
          if (i > 0) rows.add(const SizedBox(height: 10));
          final first = tiles[i];
          final second = i + 1 < tiles.length ? tiles[i + 1] : null;
          rows.add(
            SizedBox(
              height: rowHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: buildTile(first)),
                  if (second != null) ...[
                    const SizedBox(width: 10),
                    Expanded(child: buildTile(second)),
                  ],
                ],
              ),
            ),
          );
        }
        return Column(children: rows);
      },
    );
  }
}

class _StatTileCard<T> extends StatefulWidget {
  const _StatTileCard({
    required this.tile,
    required this.selectable,
    required this.selected,
    required this.secondary,
    required this.dimmed,
    required this.showSecondaryControl,
    required this.reserveSubtext,
    required this.reserveSparkline,
    required this.compact,
    required this.spacious,
    required this.onTap,
    this.onToggleSecondary,
  });

  final InteractiveStatTileData<T> tile;
  final bool selectable;
  final bool selected;
  final bool secondary;
  final bool dimmed;
  final bool showSecondaryControl;
  final bool reserveSubtext;
  final bool reserveSparkline;
  final bool compact;
  final bool spacious;
  final VoidCallback onTap;
  final VoidCallback? onToggleSecondary;

  @override
  State<_StatTileCard<T>> createState() => _StatTileCardState<T>();
}

class _StatTileCardState<T> extends State<_StatTileCard<T>> {
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }

  void _setHovered(bool next) {
    if (_hovered.value == next) return;
    if (next) {
      final scrollable = Scrollable.maybeOf(context);
      if (scrollable != null &&
          scrollable.position.isScrollingNotifier.value) {
        return;
      }
    }
    _hovered.value = next;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final tile = widget.tile;
    final selected = widget.selected;
    final secondary = widget.secondary;
    final dimmed = widget.dimmed;
    final compact = widget.compact;
    final spacious = widget.spacious;
    final accent = tile.accent ?? c.primary;
    // 未选中的卡片用克制低饱和中性色点缀微曲线，仅主轴与辅轴卡片点亮强调色，保持石墨纸白冷静质感。
    final isActiveCard = !widget.showSecondaryControl || selected || secondary;
    final sparkColor = isActiveCard
        ? accent
        : c.textTertiary.withValues(alpha: c.isDark ? 0.45 : 0.40);
    final dotColor = isActiveCard
        ? accent
        : c.textTertiary.withValues(alpha: c.isDark ? 0.55 : 0.48);
    final deltaColor = tile.deltaTrend > 0
        ? c.trendUp
        : (tile.deltaTrend < 0 ? c.trendDown : c.textTertiary);

    final inner = Padding(
      padding: EdgeInsets.fromLTRB(
        compact ? 14 : 16,
        compact ? 11 : 12,
        compact ? 14 : 16,
        compact ? 9 : 10,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // 标题行
          Row(
            children: [
              if (tile.accent != null) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: secondary ? Colors.transparent : dotColor,
                    border: secondary
                        ? Border.all(color: accent, width: 1.5)
                        : null,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  tile.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? c.textPrimary : c.textSecondary,
                  ),
                ),
              ),
              if (widget.showSecondaryControl) ...[
                const SizedBox(width: 6),
                if (selected)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: c.isDark ? 0.18 : 0.10),
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    ),
                    child: Text(
                      '主轴',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: accent,
                        height: 1.2,
                      ),
                    ),
                  )
                else
                  InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    onTap: widget.onToggleSecondary,
                    child: ValueListenableBuilder<bool>(
                      valueListenable: _hovered,
                      builder: (context, cardHovered, _) {
                        return AnimatedContainer(
                          duration:
                              QingyaMotion.duration(context, QingyaMotion.fast),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: secondary
                                ? accent
                                    .withValues(alpha: c.isDark ? 0.18 : 0.10)
                                : (cardHovered
                                    ? c.surfaceSubtle
                                    : Colors.transparent),
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                            border: Border.all(
                              color: secondary
                                  ? accent.withValues(alpha: 0.42)
                                  : (cardHovered
                                      ? c.hairline
                                      : Colors.transparent),
                            ),
                          ),
                          child: Text(
                            secondary ? '× 辅轴' : '+ 叠加',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: secondary
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: secondary
                                  ? accent
                                  : c.textTertiary.withValues(
                                      alpha: cardHovered ? 0.95 : 0.62,
                                    ),
                              height: 1.2,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
              ] else if (tile.badge != null && tile.badge!.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  tile.badge!,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: tile.badgeColor ?? c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ],
          ),
          // 锁定基线的大数字 + 内联环比
          SizedBox(
            height: compact ? 30 : (spacious ? 36 : 34),
            child: Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    QingyaRollingText(
                      text: tile.value,
                      style: TextStyle(
                        fontSize: compact ? 22 : (spacious ? 28 : 26),
                        fontWeight: FontWeight.w700,
                        color: tile.valueColor ?? c.textPrimary,
                        height: 1.08,
                        letterSpacing: -0.7,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    if (tile.deltaText != null &&
                        tile.deltaText!.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Text(
                        tile.deltaText!,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: deltaColor,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          // 固定高度副说明槽（保证下方迷你折线同一基线起步）
          if (widget.reserveSubtext)
            SizedBox(
              height: 17,
              child: Align(
                alignment: Alignment.centerLeft,
                child: tile.subtext != null && tile.subtext!.isNotEmpty
                    ? Text(
                        tile.subtext!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          // 迷你折线微图
          if (widget.reserveSparkline)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: tile.sparkline != null
                  ? QingyaSparkline(
                      values: tile.sparkline!,
                      labels: tile.sparklineLabels,
                      color: sparkColor,
                      height: spacious ? 34 : 26,
                      valueFormatter: tile.sparklineFormatter,
                    )
                  : SizedBox(height: spacious ? 34 : 26),
            ),
        ],
      ),
    );

    final contentChild = AnimatedOpacity(
      duration: QingyaMotion.duration(context, QingyaMotion.fast),
      opacity: dimmed ? 0.88 : 1.0,
      child: widget.selectable
          ? Material(
              color: Colors.transparent,
              child: InkWell(
                hoverColor: c.surfaceSubtle.withValues(alpha: 0.35),
                onTap: widget.onTap,
                child: inner,
              ),
            )
          : inner,
    );

    final card = MouseRegion(
      onEnter: (_) => _setHovered(true),
      onExit: (_) => _setHovered(false),
      child: ValueListenableBuilder<bool>(
        valueListenable: _hovered,
        child: contentChild,
        builder: (context, hovered, child) {
          final borderColor = selected
              ? accent.withValues(alpha: c.isDark ? 0.52 : 0.40)
              : (secondary
                  ? accent.withValues(alpha: c.isDark ? 0.46 : 0.36)
                  : (hovered ? c.cardHoverBorder : c.hairline));
          final shadow = selected
              ? c.selectedShadow
              : (hovered ? c.cardHoverShadow : c.cardShadow);
          return AnimatedContainer(
            duration: QingyaMotion.duration(context, QingyaMotion.fast),
            curve: QingyaMotion.enterCurve,
            decoration: BoxDecoration(
              color: selected ? c.selectSurface : c.card,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(
                color: borderColor,
                width: 1.0,
              ),
              boxShadow: shadow,
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              fit: StackFit.expand,
              children: [
                child!,
                if (c.isDark)
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    child: IgnorePointer(
                      child: AnimatedContainer(
                        duration:
                            QingyaMotion.duration(context, QingyaMotion.micro),
                        height: 1,
                        color: selected || secondary || hovered
                            ? c.topHighlightHover
                            : c.topHighlight,
                      ),
                    ),
                  ),
                // 有迷你折线时将选中指示线移至顶部，避免与底部折线基线重叠打架。
                if (selected)
                  Positioned(
                    left: 14,
                    right: 14,
                    top: widget.reserveSparkline ? 0 : null,
                    bottom: widget.reserveSparkline ? null : 0,
                    child: IgnorePointer(
                      child: Container(
                        height: 2,
                        decoration: BoxDecoration(
                          color: accent,
                          borderRadius: widget.reserveSparkline
                              ? const BorderRadius.vertical(
                                  bottom: Radius.circular(2),
                                )
                              : const BorderRadius.vertical(
                                  top: Radius.circular(2),
                                ),
                        ),
                      ),
                    ),
                  )
                else if (secondary)
                  Positioned(
                    left: 14,
                    right: 14,
                    top: widget.reserveSparkline ? 1 : null,
                    bottom: widget.reserveSparkline ? null : 1,
                    child: IgnorePointer(
                      child: SizedBox(
                        height: 2,
                        child: CustomPaint(
                          painter: _DashedAccentBarPainter(color: accent),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );

    return widget.selectable
        ? QingyaTapScale(onTap: widget.onTap, child: card)
        : card;
  }
}

class _DashedAccentBarPainter extends CustomPainter {
  const _DashedAccentBarPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;
    var x = 0.0;
    final y = size.height * 0.5;
    while (x < size.width) {
      final end = math.min(x + 5.0, size.width);
      canvas.drawLine(Offset(x, y), Offset(end, y), paint);
      x += 9.0;
    }
  }

  @override
  bool shouldRepaint(covariant _DashedAccentBarPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// 定高防抖图表容器（借鉴 oh-my-cpa ChartSurface）：
/// 加载骨架、空状态与真实图表锁定同一高度，杜绝数据切换时的版面跳动。
class ChartSurface extends StatelessWidget {
  const ChartSurface({
    super.key,
    required this.height,
    required this.child,
    this.isLoading = false,
    this.isEmpty = false,
    this.emptyTitle = '暂无数据',
    this.emptyIcon = Icons.insights_outlined,
  });

  final double height;
  final Widget child;
  final bool isLoading;
  final bool isEmpty;
  final String emptyTitle;
  final IconData emptyIcon;

  @override
  Widget build(BuildContext context) {
    final Widget content;
    if (isLoading) {
      content = KeyedSubtree(
        key: const ValueKey('loading'),
        child: QingyaChartSkeleton(height: height),
      );
    } else if (isEmpty) {
      content = KeyedSubtree(
        key: const ValueKey('empty'),
        child: Center(
          child: EmptyState(
            compact: true,
            icon: emptyIcon,
            title: emptyTitle,
          ),
        ),
      );
    } else {
      content = KeyedSubtree(
        key: const ValueKey('content'),
        child: child,
      );
    }

    return SizedBox(
      height: height,
      width: double.infinity,
      child: QingyaFadeThroughSwitcher(
        duration: QingyaMotion.standard,
        alignment: Alignment.center,
        child: content,
      ),
    );
  }
}

/// 紧凑激活筛选条（借鉴 oh-my-cpa FilterBar）：仅在有筛选条件时平滑出现。
class ActiveFilterChipData {
  const ActiveFilterChipData({
    required this.dimension,
    required this.label,
    required this.onRemove,
    this.dotColor,
  });

  final String dimension;
  final String label;
  final VoidCallback onRemove;
  final Color? dotColor;
}

class ActiveFilterStrip extends StatelessWidget {
  const ActiveFilterStrip({
    super.key,
    required this.chips,
    required this.onClearAll,
    this.trailingAction,
  });

  final List<ActiveFilterChipData> chips;
  final VoidCallback onClearAll;
  final Widget? trailingAction;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return AnimatedSize(
      duration: QingyaMotion.duration(context, QingyaMotion.fast),
      curve: QingyaMotion.enterCurve,
      child: chips.isEmpty
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final chip in chips)
                    Container(
                      height: 28,
                      padding: const EdgeInsets.only(left: 9, right: 4),
                      decoration: BoxDecoration(
                        color: c.card,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        border: Border.all(color: c.hairline),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (chip.dotColor != null) ...[
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: chip.dotColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Text(
                            '${chip.dimension} ',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 180),
                            child: Text(
                              chip.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          InkWell(
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.xs),
                            onTap: chip.onRemove,
                            child: Padding(
                              padding: const EdgeInsets.all(3),
                              child: Icon(
                                Icons.close_rounded,
                                size: 13,
                                color: c.textTertiary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  TextButton(
                    onPressed: onClearAll,
                    style: TextButton.styleFrom(
                      foregroundColor: c.textSecondary,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('清除筛选', style: TextStyle(fontSize: 12)),
                  ),
                  if (trailingAction != null) trailingAction!,
                ],
              ),
            ),
    );
  }
}
