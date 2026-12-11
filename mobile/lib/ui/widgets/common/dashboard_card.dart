import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:motor/motor.dart';

import '../../../domain/agent_meta.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import 'agent_icon.dart';
import 'glass_surface.dart';
import 'interactive_stat_tiles.dart';
import 'model_icon.dart';

/// 现代通透数据卡片：12px 柔和圆角 + 悬停层次精修（深色提亮顶部 1px 高光与发丝边，浅色轻抬接触阴影）。
class DashboardCard extends StatefulWidget {
  const DashboardCard({
    super.key,
    required this.child,
    this.title,
    this.subtitle,
    this.trailing,
    this.padding,
    this.backgroundColor,
    this.borderColor,
    this.expandChild = false,
    this.headerDivider = false,
    this.onTap,
  });

  final Widget child;
  final String? title;
  final String? subtitle;
  final Widget? trailing;
  final EdgeInsetsGeometry? padding;
  final Color? backgroundColor;
  final Color? borderColor;
  final bool expandChild;
  final bool headerDivider;
  final VoidCallback? onTap;

  @override
  State<DashboardCard> createState() => _DashboardCardState();
}

class _DashboardCardState extends State<DashboardCard> {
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
    final wide = isWideLayout(context);
    final effectivePadding = widget.padding ?? EdgeInsets.all(wide ? 18 : 16);

    final cardBody = Padding(
      padding: effectivePadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: widget.expandChild ? MainAxisSize.max : MainAxisSize.min,
        children: [
          if (widget.title != null || widget.trailing != null) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (widget.title != null)
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.title!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                            letterSpacing: -0.15,
                          ),
                        ),
                        if (widget.subtitle != null &&
                            widget.subtitle!.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            widget.subtitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                if (widget.trailing != null) ...[
                  const SizedBox(width: 10),
                  widget.trailing!,
                ],
              ],
            ),
            if (widget.headerDivider) ...[
              const SizedBox(height: 12),
              Divider(height: 1, color: c.divider),
              const SizedBox(height: 12),
            ] else
              const SizedBox(height: 14),
          ],
          if (widget.expandChild) Expanded(child: widget.child) else widget.child,
        ],
      ),
    );

    final interactiveBody = widget.onTap == null
        ? cardBody
        : Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onTap,
              hoverColor: c.surfaceHover.withValues(alpha: 0.32),
              child: cardBody,
            ),
          );

    final cardShell = ValueListenableBuilder<bool>(
      valueListenable: _hovered,
      child: interactiveBody,
      builder: (context, hovered, child) {
        final hoverActive = hovered && wide;
        final reduced = QingyaMotion.isReduced(context);
        final baseBorder = widget.borderColor ?? c.hairline;
        final hoverBorder = widget.borderColor ?? c.cardHoverBorder;

        Widget buildDecorated(double t) {
          final border = Color.lerp(baseBorder, hoverBorder, t) ?? baseBorder;
          final shadow = BoxShadow.lerpList(c.cardShadow, c.cardHoverShadow, t);
          final highlight = Color.lerp(c.topHighlight, c.topHighlightHover, t);
          return Container(
            decoration: BoxDecoration(
              color: widget.backgroundColor ?? c.card,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: border),
              boxShadow: shadow,
            ),
            clipBehavior: Clip.antiAlias,
            child: c.isDark
                ? Stack(
                    fit: widget.expandChild ? StackFit.expand : StackFit.loose,
                    children: [
                      child!,
                      Positioned(
                        left: 0,
                        right: 0,
                        top: 0,
                        child: IgnorePointer(
                          child: SizedBox(
                            height: 1,
                            child: ColoredBox(
                              color: highlight ?? c.topHighlight,
                            ),
                          ),
                        ),
                      ),
                    ],
                  )
                : child,
          );
        }

        if (reduced || !wide) {
          return buildDecorated(0.0);
        }

        return SingleMotionBuilder(
          motion: QingyaMotion.springSnappy,
          value: hoverActive ? 1.0 : 0.0,
          active: !reduced,
          child: child,
          builder: (context, t, _) => buildDecorated(t.clamp(0.0, 1.0)),
        );
      },
    );

    final wrapped = MouseRegion(
      onEnter: (_) => _setHovered(true),
      onExit: (_) => _setHovered(false),
      child: cardShell,
    );

    return widget.onTap == null
        ? wrapped
        : QingyaTapScale(
            onTap: widget.onTap,
            pressedScale: 0.988,
            child: wrapped,
          );
  }
}

/// 一体化柔和指标带（宽屏 4 格横排，手机端干净 2×2 拼格）。
class MetricStripItem {
  const MetricStripItem({
    required this.label,
    required this.value,
    this.subtext,
    this.badge,
    this.badgeColor,
    this.badgeBg,
    this.accent,
    this.progress,
    this.onTap,
  });

  final String label;
  final String value;
  final String? subtext;
  final String? badge;
  final Color? badgeColor;
  final Color? badgeBg;
  final Color? accent;
  final double? progress;
  final VoidCallback? onTap;
}

class MetricStrip extends StatelessWidget {
  const MetricStrip({
    super.key,
    required this.items,
  });

  final List<MetricStripItem> items;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

    return LayoutBuilder(
      builder: (context, constraints) {
        final availW = constraints.maxWidth;
        final useHorizontal = availW >= 560 || items.length <= 2;
        final spacious = availW >= 700;

        Widget buildCell(MetricStripItem item) {
          final inner = Padding(
            padding: EdgeInsets.fromLTRB(
              spacious ? 20 : 15,
              spacious ? 16 : 14,
              spacious ? 18 : 14,
              spacious ? 16 : 13,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    if (item.accent != null) ...[
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: item.accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        item.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                    if (item.badge != null && item.badge!.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: item.badgeBg ?? c.surfaceSubtle,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                        ),
                        child: Text(
                          item.badge!,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            fontFeatures: kTabularFigures,
                            color: item.badgeColor ?? c.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 10),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: QingyaRollingText(
                    text: item.value,
                    style: TextStyle(
                      fontSize: spacious ? 25 : 22,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                      height: 1.08,
                      letterSpacing: -0.7,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                if (item.progress != null) ...[
                  QingyaProgressBar(
                    value: item.progress!,
                    color: item.accent ?? c.textPrimary,
                    height: 3,
                  ),
                  const SizedBox(height: 6),
                ],
                if (item.subtext != null && item.subtext!.isNotEmpty)
                  Text(
                    item.subtext!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
              ],
            ),
          );

          if (item.onTap == null) return inner;
          return QingyaTapScale(
            onTap: item.onTap,
            pressedScale: 0.98,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                hoverColor: c.surfaceSubtle.withValues(alpha: 0.6),
                onTap: item.onTap,
                child: inner,
              ),
            ),
          );
        }

        final decoration = BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(color: c.hairline),
          boxShadow: c.cardShadow,
        );

        if (useHorizontal) {
          return Container(
            decoration: decoration,
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: spacious ? 118 : 108),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < items.length; i++) ...[
                      if (i > 0) Container(width: 1, color: c.divider),
                      Expanded(child: buildCell(items[i])),
                    ],
                  ],
                ),
              ),
            ),
          );
        }

        // 窄容器 / 手机端：柔和 2×2 拼格（每行固定统一最小高度，避免上下两行高矮不一）
        final rows = <Widget>[];
        for (var i = 0; i < items.length; i += 2) {
          if (i > 0) rows.add(Divider(height: 1, color: c.divider));
          final first = items[i];
          final second = i + 1 < items.length ? items[i + 1] : null;
          rows.add(
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 108),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: buildCell(first)),
                    if (second != null) ...[
                      Container(width: 1, color: c.divider),
                      Expanded(child: buildCell(second)),
                    ],
                  ],
                ),
              ),
            ),
          );
        }
        return Container(
          decoration: decoration,
          clipBehavior: Clip.antiAlias,
          child: Column(children: rows),
        );
      },
    );
  }
}

/// 轻柔语义状态胶囊（无硬边框，柔和底色 + 精致状态点）。
class StateBadge extends StatelessWidget {
  const StateBadge({
    super.key,
    required this.state,
    this.compact = false,
  });

  final SessionState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = c.stateColor(state);
    final bg = c.stateSoft(state);
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 10,
        vertical: compact ? 3 : 4,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          QingyaBreathingDot(
            color: fg,
            size: compact ? 5.5 : 6,
            breathing: state == SessionState.working ||
                state == SessionState.confirm,
          ),
          const SizedBox(width: 5),
          Text(
            state.labelZh,
            style: TextStyle(
              fontSize: compact ? 11 : 11.5,
              fontWeight: FontWeight.w600,
              color: fg,
              height: 1.1,
            ),
          ),
        ],
      ),
    );
  }
}

/// 极简去套框代理渠道标识：官方工具图标 + 清晰名称，不再双层套框。
class AgentBadge extends StatelessWidget {
  const AgentBadge({
    super.key,
    required this.agent,
    this.compact = false,
    this.pill = false,
  });

  final String agent;
  final bool compact;
  final bool pill;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final label = agentDisplayName(agent);

    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AgentIcon(
          agent: agent,
          size: compact ? 14 : 15,
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: compact ? 12 : 12.5,
              fontWeight: FontWeight.w500,
              color: c.textPrimary,
              height: 1.15,
            ),
          ),
        ),
      ],
    );

    if (!pill) return row;

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 10,
        vertical: compact ? 3.5 : 4.5,
      ),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.72 : 0.85),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: row,
    );
  }
}

/// 平滑分段切换条：柔和凹槽底 + 跟手平移的浮起高亮滑块 + 轻触感反馈。
class SegmentedToggle<T> extends StatefulWidget {
  const SegmentedToggle({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.onChangedWithOrigin,
    this.compact = false,
  });

  final T value;
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;
  final void Function(T value, Offset? globalOrigin)? onChangedWithOrigin;
  final bool compact;

  @override
  State<SegmentedToggle<T>> createState() => _SegmentedToggleState<T>();
}

class _SegmentedToggleState<T> extends State<SegmentedToggle<T>> {
  final _trackKey = GlobalKey();
  late List<GlobalKey> _itemKeys;
  double? _pillLeft;
  double? _pillWidth;
  bool _hasAnimatedOnce = false;

  @override
  void initState() {
    super.initState();
    _itemKeys = List<GlobalKey>.generate(
      widget.options.length,
      (_) => GlobalKey(),
    );
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant SegmentedToggle<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.options.length != widget.options.length) {
      _itemKeys = List<GlobalKey>.generate(
        widget.options.length,
        (_) => GlobalKey(),
      );
      _pillLeft = null;
      _pillWidth = null;
      _hasAnimatedOnce = false;
    }
    if (oldWidget.value != widget.value ||
        oldWidget.compact != widget.compact ||
        oldWidget.options.length != widget.options.length) {
      _scheduleMeasure();
    }
  }

  void _scheduleMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _measureSelected();
    });
  }

  void _measureSelected() {
    final idx = widget.options.indexWhere((o) => o.$1 == widget.value);
    if (idx < 0 || idx >= _itemKeys.length) {
      if (_pillLeft != null || _pillWidth != null) {
        setState(() {
          _pillLeft = null;
          _pillWidth = null;
        });
      }
      return;
    }
    final trackBox =
        _trackKey.currentContext?.findRenderObject() as RenderBox?;
    final itemBox =
        _itemKeys[idx].currentContext?.findRenderObject() as RenderBox?;
    if (trackBox == null ||
        itemBox == null ||
        !trackBox.attached ||
        !itemBox.attached) {
      return;
    }
    final offset = itemBox.localToGlobal(Offset.zero, ancestor: trackBox);
    final left = offset.dx;
    final width = itemBox.size.width;
    if (width <= 0) return;
    if (_pillLeft == null ||
        (_pillLeft! - left).abs() > 0.5 ||
        (_pillWidth! - width).abs() > 0.5) {
      setState(() {
        _hasAnimatedOnce = _pillLeft != null;
        _pillLeft = left;
        _pillWidth = width;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final hasMeasured = _pillLeft != null && _pillWidth != null;
    final disableAnim = QingyaMotion.isReduced(context);

    final thumbColor = c.isDark
        ? Color.lerp(c.cardElevated, Colors.white, 0.08)!
        : c.cardElevated;
    final thumbBorder = c.isDark
        ? Colors.white.withValues(alpha: 0.12)
        : c.hairline;

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.isDark
            ? Color.lerp(c.surfaceSubtle, Colors.black, 0.22)!
            : c.surfaceSubtle,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.hairline, width: 0.8),
      ),
      child: Stack(
        key: _trackKey,
        children: [
          if (hasMeasured)
            MotionBuilder<Offset>(
              motion: QingyaMotion.springSnappy,
              value: Offset(_pillLeft!, _pillWidth!),
              converter: const OffsetMotionConverter(),
              active: !disableAnim && _hasAnimatedOnce,
              builder: (context, metrics, _) {
                return Positioned(
                  left: metrics.dx,
                  top: 0,
                  bottom: 0,
                  width: metrics.dy.clamp(0.0, double.infinity),
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: thumbColor,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: thumbBorder, width: 0.8),
                        boxShadow: [
                          BoxShadow(
                            color: c.shadow,
                            blurRadius: 6,
                            offset: const Offset(0, 1.5),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < widget.options.length; i++)
                GestureDetector(
                  key: _itemKeys[i],
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    final key = widget.options[i].$1;
                    if (key != widget.value) {
                      qingyaHapticSelection();
                      if (widget.onChangedWithOrigin != null) {
                        final itemBox = _itemKeys[i]
                            .currentContext
                            ?.findRenderObject() as RenderBox?;
                        final origin = (itemBox != null && itemBox.hasSize)
                            ? itemBox
                                .localToGlobal(itemBox.size.center(Offset.zero))
                            : null;
                        widget.onChangedWithOrigin!(key, origin);
                      } else {
                        widget.onChanged(key);
                      }
                    }
                  },
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: widget.compact ? 10 : 12,
                      vertical: widget.compact ? 5 : 6.5,
                    ),
                    decoration: (!hasMeasured &&
                            widget.options[i].$1 == widget.value)
                        ? BoxDecoration(
                            color: thumbColor,
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(color: thumbBorder, width: 0.8),
                            boxShadow: [
                              BoxShadow(
                                color: c.shadow,
                                blurRadius: 6,
                                offset: const Offset(0, 1.5),
                              ),
                            ],
                          )
                        : null,
                    child: AnimatedDefaultTextStyle(
                      duration: QingyaMotion.duration(
                        context,
                        QingyaMotion.fast,
                      ),
                      curve: QingyaMotion.enterCurve,
                      style: TextStyle(
                        fontSize: widget.compact ? 12 : 12.5,
                        fontWeight: widget.options[i].$1 == widget.value
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: widget.options[i].$1 == widget.value
                            ? c.textPrimary
                            : c.textSecondary,
                        height: 1.1,
                      ),
                      child: Text(widget.options[i].$2),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 无硬边框柔和筛选胶囊（移动端自动加高满足触控手感，附带轻触感和平滑选中过渡）。
class FilterPill extends StatelessWidget {
  const FilterPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.count,
    this.dotColor,
    this.agent,
    this.model,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int? count;
  final Color? dotColor;
  final String? agent;
  final String? model;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final compact = !isWideLayout(context);

    void handleTap() {
      qingyaHapticSelection();
      onTap();
    }

    final accent = dotColor ?? c.primary;
    final isMutedZero = !selected && count == 0;
    final bgColor = selected
        ? (dotColor != null
            ? accent.withValues(alpha: c.isDark ? 0.18 : 0.12)
            : (c.isDark
                ? Color.lerp(c.cardElevated, Colors.white, 0.10)!
                : c.textPrimary.withValues(alpha: 0.09)))
        : (c.isDark
            ? c.surfaceSubtle.withValues(alpha: 0.55)
            : c.surfaceSubtle.withValues(alpha: 0.78));
    final borderColor = selected
        ? (dotColor != null
            ? accent.withValues(alpha: c.isDark ? 0.44 : 0.36)
            : (c.isDark
                ? Colors.white.withValues(alpha: 0.18)
                : c.textPrimary.withValues(alpha: 0.20)))
        : c.hairline;
    final fgColor = selected
        ? (dotColor != null && !c.isDark ? accent : c.textPrimary)
        : (isMutedZero ? c.textTertiary : c.textSecondary);
    final countColor = selected
        ? (dotColor != null ? accent : c.textSecondary)
        : c.textTertiary;

    return QingyaTapScale(
      onTap: handleTap,
      pressedScale: 0.96,
      child: AnimatedOpacity(
        duration: QingyaMotion.duration(context, QingyaMotion.fast),
        opacity: isMutedZero ? 0.62 : 1.0,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.fast),
          curve: QingyaMotion.enterCurve,
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            border: Border.all(color: borderColor, width: 0.85),
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            child: InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              hoverColor: selected ? null : c.surfaceHover,
              onTap: handleTap,
              child: Container(
                constraints: BoxConstraints(minHeight: compact ? 34 : 30),
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 11 : 10,
                  vertical: compact ? 6 : 4.5,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (agent != null && agent!.trim().isNotEmpty) ...[
                      AgentIcon(agent: agent!, size: 14),
                      const SizedBox(width: 6),
                    ] else if (model != null && model!.trim().isNotEmpty) ...[
                      ModelIcon(model: model!, size: 14),
                      const SizedBox(width: 6),
                    ] else if (dotColor != null) ...[
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                        color: fgColor,
                        height: 1.15,
                      ),
                    ),
                    if (count != null) ...[
                      const SizedBox(width: 5),
                      Text(
                        '$count',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          fontFeatures: kTabularFigures,
                          color: countColor,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 精简紧凑的性能与次级指标项（用于用量、调用记录与会话详情页的次级条）。
class CompactPerfItem {
  const CompactPerfItem({
    required this.label,
    required this.value,
    required this.accent,
    this.valueColor,
    this.active = false,
    this.secondary = false,
    this.gaugeProgress,
    this.gaugeReversed = false,
    this.tag,
    this.hint,
    this.tooltip,
    this.onTap,
  });

  final String label;
  final String value;
  final Color accent;
  final Color? valueColor;
  final bool active;

  /// 是否作为右轴辅指标叠加显示于主趋势图。
  final bool secondary;

  /// 可选三段区间脉搏游标进度（0.0..1.0）；未传入时保持极简纯文本单行高度。
  final double? gaugeProgress;

  /// false: 左绿中黄右红（如首字延时）；true: 左红中黄右绿（如生成速度/命中）。
  final bool gaugeReversed;
  final String? tag;
  final String? hint;
  final String? tooltip;
  final VoidCallback? onTap;
}

/// 精简紧凑的性能与缓存次级指标条：
/// - 宽屏单行 4 格横排（~44px），不抢占主指标卡与图表的首屏空间
/// - 窄屏紧凑 2×2 排布（~78px），完整保留点击切换与悬停明细提示
class CompactPerfStrip extends StatelessWidget {
  const CompactPerfStrip({
    super.key,
    required this.items,
  });

  final List<CompactPerfItem> items;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

    return LayoutBuilder(
      builder: (context, constraints) {
        final availW = constraints.maxWidth;
        final singleRow = availW >= 680;
        final showDetailHint = availW >= 1080;
        final anyHasGauge = items.any((e) => e.gaugeProgress != null);

        Widget buildCell(CompactPerfItem item) {
          final isHighlighted = item.active || item.secondary;
          final bg = item.active
              ? item.accent.withValues(alpha: c.isDark ? 0.14 : 0.08)
              : (item.secondary
                  ? item.accent.withValues(alpha: c.isDark ? 0.09 : 0.055)
                  : Colors.transparent);

          final hasTag = singleRow && item.tag != null && item.tag!.isNotEmpty;
          final hasHint =
              showDetailHint && item.hint != null && item.hint!.isNotEmpty;

          final mainRow = Row(
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: item.secondary ? Colors.transparent : item.accent,
                  border: item.secondary
                      ? Border.all(color: item.accent, width: 1.5)
                      : null,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: singleRow ? 12 : 11.5,
                  fontWeight: isHighlighted ? FontWeight.w600 : FontWeight.w500,
                  color: isHighlighted ? item.accent : c.textSecondary,
                ),
              ),
              const SizedBox(width: 8),
              if (singleRow) ...[
                Flexible(
                  flex: 2,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: QingyaRollingText(
                      text: item.value,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: item.valueColor ?? c.textPrimary,
                        height: 1.1,
                        letterSpacing: -0.2,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                ),
                if (hasTag) ...[
                  const SizedBox(width: 6),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: isHighlighted
                              ? item.accent
                                  .withValues(alpha: c.isDark ? 0.24 : 0.14)
                              : c.surfaceSubtle,
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                        ),
                        child: Text(
                          item.tag!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: isHighlighted
                                ? item.accent
                                : c.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ] else if (hasHint) ...[
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      item.hint!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontSize: 11,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                ],
              ] else
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: QingyaRollingText(
                        text: item.value,
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: item.valueColor ?? c.textPrimary,
                          height: 1.1,
                          letterSpacing: -0.2,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          );

          Widget content = Padding(
            padding: EdgeInsets.symmetric(
              horizontal: singleRow ? 14 : 12,
              vertical: anyHasGauge
                  ? (singleRow ? 6.5 : 6.0)
                  : (singleRow ? 10 : 9),
            ),
            child: anyHasGauge
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      mainRow,
                      const SizedBox(height: 4.5),
                      _MicroPulseGauge(
                        progress: item.gaugeProgress,
                        reversed: item.gaugeReversed,
                        accent: item.valueColor ?? item.accent,
                      ),
                    ],
                  )
                : mainRow,
          );

          if (item.onTap != null) {
            content = QingyaTapScale(
              onTap: item.onTap,
              pressedScale: 0.98,
              child: Material(
                color: bg,
                child: InkWell(
                  hoverColor: c.surfaceSubtle.withValues(alpha: 0.6),
                  onTap: item.onTap,
                  child: content,
                ),
              ),
            );
          } else if (isHighlighted) {
            content = ColoredBox(color: bg, child: content);
          }

          if (item.tooltip != null && item.tooltip!.isNotEmpty) {
            content = Tooltip(message: item.tooltip!, child: content);
          }
          return content;
        }

        final decoration = BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(color: c.hairline),
          boxShadow: c.cardShadow,
        );

        if (singleRow) {
          return Container(
            decoration: decoration,
            clipBehavior: Clip.antiAlias,
            child: IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < items.length; i++) ...[
                    if (i > 0) Container(width: 1, color: c.divider),
                    Expanded(child: buildCell(items[i])),
                  ],
                ],
              ),
            ),
          );
        }

        final rows = <Widget>[];
        for (var i = 0; i < items.length; i += 2) {
          if (i > 0) rows.add(Divider(height: 1, color: c.divider));
          final first = items[i];
          final second = i + 1 < items.length ? items[i + 1] : null;
          rows.add(
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: buildCell(first)),
                  if (second != null) ...[
                    Container(width: 1, color: c.divider),
                    Expanded(child: buildCell(second)),
                  ],
                ],
              ),
            ),
          );
        }
        return Container(
          decoration: decoration,
          clipBehavior: Clip.antiAlias,
          child: Column(mainAxisSize: MainAxisSize.min, children: rows),
        );
      },
    );
  }
}

/// 性能脉搏微刻度轨：低饱和三段色带 + 带描边的当前档位游标点（无样本时保留淡轨以对齐同行基线）。
class _MicroPulseGauge extends StatelessWidget {
  const _MicroPulseGauge({
    required this.progress,
    required this.reversed,
    required this.accent,
  });

  final double? progress;
  final bool reversed;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final hasValue = progress != null;
    final t = (progress ?? 0.0).clamp(0.04, 0.96);
    final colors = reversed
        ? [
            c.confirm.withValues(alpha: hasValue ? (c.isDark ? 0.34 : 0.28) : 0.12),
            c.working.withValues(alpha: hasValue ? (c.isDark ? 0.34 : 0.28) : 0.12),
            c.done.withValues(alpha: hasValue ? (c.isDark ? 0.38 : 0.32) : 0.12),
          ]
        : [
            c.done.withValues(alpha: hasValue ? (c.isDark ? 0.38 : 0.32) : 0.12),
            c.working.withValues(alpha: hasValue ? (c.isDark ? 0.34 : 0.28) : 0.12),
            c.confirm.withValues(alpha: hasValue ? (c.isDark ? 0.34 : 0.28) : 0.12),
          ];

    return SizedBox(
      height: 8,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth;
          final dotX = (w * t).clamp(4.0, math.max(4.0, w - 4.0)).toDouble();
          return Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.centerLeft,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
                child: SizedBox(
                  height: 3.5,
                  width: w,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(flex: 38, child: ColoredBox(color: colors[0])),
                      const SizedBox(width: 1.5),
                      Expanded(flex: 32, child: ColoredBox(color: colors[1])),
                      const SizedBox(width: 1.5),
                      Expanded(flex: 30, child: ColoredBox(color: colors[2])),
                    ],
                  ),
                ),
              ),
              if (hasValue)
                Positioned(
                  left: dotX - 4.0,
                  child: Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: accent,
                      shape: BoxShape.circle,
                      border: Border.all(color: c.card, width: 1.5),
                      boxShadow: [
                        BoxShadow(
                          color: accent.withValues(alpha: 0.28),
                          blurRadius: 4,
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// 轻芽品牌虚线发丝分隔线：替代生硬实线分割，保持卡片与列表的精巧纸墨呼吸感。
class QingyaDashedDivider extends StatelessWidget {
  const QingyaDashedDivider({
    super.key,
    this.color,
    this.height = 1,
    this.dashWidth = 3.5,
    this.dashGap = 3.5,
    this.horizontalIndent = 0,
  });

  final Color? color;
  final double height;
  final double dashWidth;
  final double dashGap;
  final double horizontalIndent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final lineColor = color ??
        (c.isDark
            ? c.hairline.withValues(alpha: 0.9)
            : c.divider.withValues(alpha: 0.95));
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: horizontalIndent),
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: CustomPaint(
          painter: _QingyaDashedLinePainter(
            color: lineColor,
            dashWidth: dashWidth,
            dashGap: dashGap,
          ),
        ),
      ),
    );
  }
}

class _QingyaDashedLinePainter extends CustomPainter {
  const _QingyaDashedLinePainter({
    required this.color,
    required this.dashWidth,
    required this.dashGap,
  });

  final Color color;
  final double dashWidth;
  final double dashGap;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = size.height.clamp(0.7, 1.5)
      ..strokeCap = StrokeCap.round;
    final y = size.height / 2;
    var x = 0.0;
    final step = dashWidth + dashGap;
    while (x < size.width) {
      final end = math.min(x + dashWidth, size.width);
      canvas.drawLine(Offset(x, y), Offset(end, y), paint);
      x += step;
    }
  }

  @override
  bool shouldRepaint(covariant _QingyaDashedLinePainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.dashWidth != dashWidth ||
      oldDelegate.dashGap != dashGap;
}
