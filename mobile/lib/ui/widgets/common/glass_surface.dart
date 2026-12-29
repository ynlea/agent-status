import 'dart:async';
import 'dart:ui';

import 'package:animations/animations.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:motor/motor.dart';

import '../../../data/desktop/desktop_monitor.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';

/// 移动端轻点选触感反馈（分段切换、筛选胶囊、顶栏按钮等，仅在触屏设备生效）。
void qingyaHapticSelection() {
  if (kIsWeb) return;
  if (defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS) {
    unawaited(HapticFeedback.selectionClick());
  }
}

/// 移动端轻冲击触感反馈（下拉刷新触发等，仅在触屏设备生效）。
void qingyaHapticLight() {
  if (kIsWeb) return;
  if (defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS) {
    unawaited(HapticFeedback.lightImpact());
  }
}

/// 全站统一风格的下拉刷新容器（适配深浅色主题浮层底色，并附带轻触感反馈）。
class QingyaRefreshIndicator extends StatelessWidget {
  const QingyaRefreshIndicator({
    super.key,
    required this.onRefresh,
    required this.child,
  });

  final Future<void> Function() onRefresh;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return RefreshIndicator(
      color: c.textPrimary,
      backgroundColor: c.cardElevated,
      displacement: 34,
      strokeWidth: 2.2,
      onRefresh: () {
        qingyaHapticLight();
        return onRefresh();
      },
      child: child,
    );
  }
}

/// 顶部对齐的轻淡穿切换容器（基于官方 `animations` 淡穿转场，避免内容高度变化时的居中跳动）。
class QingyaFadeSwitcher extends StatelessWidget {
  const QingyaFadeSwitcher({
    super.key,
    required this.child,
    this.duration = QingyaMotion.standard,
  });

  final Widget child;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    return QingyaFadeThroughSwitcher(
      duration: duration,
      alignment: Alignment.topCenter,
      child: child,
    );
  }
}

/// 现代通透毛玻璃容器：背景高斯模糊 + 半透明柔光底色 + 精致顶部高光边。
class GlassSurface extends StatelessWidget {
  const GlassSurface({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(QingyaRadius.md)),
    this.blur = 20,
    this.padding,
    this.color,
    this.borderColor,
    this.shadows,
    this.showTopSheen = true,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final double blur;
  final EdgeInsetsGeometry? padding;
  final Color? color;
  final Color? borderColor;
  final List<BoxShadow>? shadows;
  final bool showTopSheen;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fill = color ?? c.glass;
    final rim = borderColor ?? c.glassBorder;

    return Container(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: shadows,
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: BackdropFilter(
          filter: ImageFilter.blur(
            sigmaX: blur,
            sigmaY: blur,
            tileMode: TileMode.clamp,
          ),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              color: fill,
              gradient: showTopSheen
                  ? LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: c.isDark
                          ? [
                              Colors.white.withValues(alpha: 0.06),
                              Colors.white.withValues(alpha: 0.01),
                            ]
                          : [
                              Colors.white.withValues(alpha: 0.55),
                              Colors.white.withValues(alpha: 0.12),
                            ],
                    )
                  : null,
              border: Border.all(color: rim, width: 0.8),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// 轻柔按压缩放反馈，让卡片与按钮点击更有质感。
class QingyaTapScale extends StatefulWidget {
  const QingyaTapScale({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.pressedScale = 0.985,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double pressedScale;

  @override
  State<QingyaTapScale> createState() => _QingyaTapScaleState();
}

class _QingyaTapScaleState extends State<QingyaTapScale> {
  bool _pressed = false;
  Offset? _downPos;
  Timer? _pressDelay;

  void _cancelPressDelay() {
    _pressDelay?.cancel();
    _pressDelay = null;
  }

  void _releasePress() {
    _cancelPressDelay();
    _downPos = null;
    if (_pressed && mounted) {
      setState(() => _pressed = false);
    }
  }

  @override
  void dispose() {
    _cancelPressDelay();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = QingyaMotion.isReduced(context);
    if ((widget.onTap == null && widget.onLongPress == null) || reduced) {
      return widget.child;
    }
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        // 若列表正在滚动中，不触发按压缩放，避免打断滑动观感。
        final scrollable = Scrollable.maybeOf(context);
        if (scrollable != null &&
            scrollable.position.isScrollingNotifier.value) {
          return;
        }
        _downPos = e.position;
        _cancelPressDelay();
        // 类似 iOS delaysContentTouches：延迟 55ms 再缩放，手指开始滑动时零重建零卡顿。
        _pressDelay = Timer(const Duration(milliseconds: 55), () {
          if (mounted && _downPos != null && !_pressed) {
            setState(() => _pressed = true);
          }
        });
      },
      onPointerMove: (e) {
        final start = _downPos;
        if (start != null && (e.position - start).distance > 6) {
          _releasePress();
        }
      },
      onPointerUp: (_) => _releasePress(),
      onPointerCancel: (_) => _releasePress(),
      child: SingleMotionBuilder(
        motion: QingyaMotion.springTap,
        value: _pressed ? widget.pressedScale : 1.0,
        active: !reduced,
        child: widget.child,
        builder: (context, scale, child) {
          return Transform.scale(
            scale: scale,
            child: child,
          );
        },
      ),
    );
  }
}

/// 顶栏统一圆形/轻方图标按钮（移动端保证 40-44px 舒适触控区）。
class QingyaHeaderIconButton extends StatelessWidget {
  const QingyaHeaderIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.loading = false,
    this.highlighted = false,
    this.badgeDot = false,
    this.badgeColor,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final bool loading;
  final bool highlighted;
  final bool badgeDot;
  final Color? badgeColor;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final compact = !isWideLayout(context);
    final size = compact ? 40.0 : 34.0;

    final VoidCallback? handleTap = loading || onTap == null
        ? null
        : () {
            if (compact) qingyaHapticSelection();
            onTap!();
          };

    final btn = QingyaTapScale(
      onTap: handleTap,
      pressedScale: 0.94,
      child: SizedBox(
        width: size,
        height: size,
        child: Material(
          color: highlighted
              ? c.textPrimary
              : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.72 : 0.78),
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          child: InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            onTap: handleTap,
            child: Stack(
              alignment: Alignment.center,
              children: [
                if (loading)
                  SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: highlighted ? c.card : c.textPrimary,
                    ),
                  )
                else
                  Icon(
                    icon,
                    size: compact ? 19 : 17,
                    color: highlighted ? c.card : c.textSecondary,
                  ),
                if (badgeDot && !loading)
                  Positioned(
                    right: compact ? 8 : 6,
                    top: compact ? 8 : 6,
                    child: Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: badgeColor ?? c.confirm,
                        shape: BoxShape.circle,
                        border: Border.all(color: c.card, width: 1.2),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );

    if (tooltip == null || tooltip!.isEmpty) return btn;
    return Tooltip(message: tooltip!, child: btn);
  }
}

/// 顶栏胶囊式文字操作按钮（如「历史」「记录」「添加」），接入弹簧按压与轻悬停反馈。
class QingyaHeaderActionPill extends StatefulWidget {
  const QingyaHeaderActionPill({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.primary = false,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool primary;

  @override
  State<QingyaHeaderActionPill> createState() => _QingyaHeaderActionPillState();
}

class _QingyaHeaderActionPillState extends State<QingyaHeaderActionPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final compact = !isWideLayout(context);
    final disabled = widget.onTap == null;
    final bg = widget.primary
        ? (_hovered && !disabled
            ? c.textPrimary.withValues(alpha: 0.90)
            : c.textPrimary)
        : (_hovered && !disabled
            ? c.surfaceHover
            : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.78 : 0.85));
    final fg = widget.primary ? c.card : c.textPrimary;
    final border = widget.primary
        ? Colors.transparent
        : (_hovered && !disabled ? c.cardHoverBorder : c.hairline);

    final VoidCallback? handleTap = disabled
        ? null
        : () {
            if (compact) qingyaHapticSelection();
            widget.onTap!();
          };

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: QingyaTapScale(
        onTap: handleTap,
        pressedScale: 0.96,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.micro),
          curve: QingyaMotion.enterCurve,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            border: Border.all(color: border, width: 0.8),
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            child: InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              hoverColor: Colors.transparent,
              onTap: handleTap,
              child: Container(
                height: compact ? 38 : 34,
                padding: EdgeInsets.symmetric(horizontal: compact ? 13 : 12),
                alignment: Alignment.center,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.icon != null) ...[
                      Icon(widget.icon, size: 15, color: fg),
                      const SizedBox(width: 5),
                    ],
                    Text(
                      widget.label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: fg,
                        height: 1.1,
                      ),
                    ),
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

/// 全站统一半透明吸顶页头：
/// - 手机端保持单行等高纯图标风格（最多 2～3 个操作按钮，最右侧支持直达设置）
/// - 桌面端与手机端统一留白与毛玻璃质感，宽屏按需附带第二行精简工具条
class QingyaGlassHeader extends StatelessWidget {
  const QingyaGlassHeader({
    super.key,
    required this.title,
    this.leading,
    this.titleTrailing,
    this.actions = const [],
    this.bottom,
    this.showMobileSettings = false,
    this.loading = false,
    this.maxWidth = kQingyaFluidMaxWidth,
  });

  final String title;
  final Widget? leading;
  final Widget? titleTrailing;
  final List<Widget> actions;
  final Widget? bottom;
  final bool showMobileSettings;
  final bool loading;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final topPad = MediaQuery.paddingOf(context).top;
    final sidebar = QingyaSidebarScope.maybeOf(context);
    final themeToggle = QingyaThemeToggleScope.maybeOf(context);
    final inDrawer = QingyaDrawerStack.maybeOf(context) != null;
    final showSidebarToggle = wide && sidebar != null && !inDrawer;
    final showThemeToggle = wide && !inDrawer && themeToggle != null;

    final effectiveActions = <Widget>[
      ...actions,
      if (!wide && showMobileSettings)
        QingyaHeaderIconButton(
          icon: Icons.tune_rounded,
          tooltip: '设置',
          onTap: () => context.push('/mobile-settings'),
        ),
    ];

    final screenWidth = MediaQuery.sizeOf(context).width;
    final headerRightPad = screenWidth >= 2100
        ? 32.0
        : (screenWidth >= 1680 ? 28.0 : (wide ? 22.0 : 16.0));
    final headerLeftPad = showSidebarToggle
        ? (screenWidth >= 2100 ? 24.0 : 16.0)
        : (wide ? qingyaHorizontalPadding(context) : 18.0);

    final headerBody = Padding(
      padding: EdgeInsets.fromLTRB(
        headerLeftPad,
        wide ? 11 : 10,
        headerRightPad,
        bottom != null ? 10 : (wide ? 11 : 10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(minHeight: wide ? 36 : 40),
            child: Row(
              children: [
                if (showSidebarToggle) ...[
                  _SidebarBreadcrumbToggle(
                    collapsed: sidebar.collapsed,
                    onTap: sidebar.onToggle,
                  ),
                  Container(
                    width: 1,
                    height: 16,
                    margin: const EdgeInsets.symmetric(horizontal: 10),
                    color: c.border,
                  ),
                ],
                if (leading != null) ...[
                  leading!,
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize:
                                showSidebarToggle ? 16.5 : (wide ? 19 : 21),
                            fontWeight: showSidebarToggle
                                ? FontWeight.w600
                                : FontWeight.w700,
                            color: c.textPrimary,
                            letterSpacing: -0.3,
                            height: 1.15,
                          ),
                        ),
                      ),
                      if (titleTrailing != null) ...[
                        const SizedBox(width: 8),
                        Flexible(child: titleTrailing!),
                      ],
                    ],
                  ),
                ),
                if (effectiveActions.isNotEmpty || showThemeToggle)
                  const SizedBox(width: 10),
                for (var i = 0; i < effectiveActions.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  effectiveActions[i],
                ],
                if (showThemeToggle) ...[
                  if (effectiveActions.isNotEmpty)
                    Container(
                      width: 1,
                      height: 16,
                      margin: const EdgeInsets.symmetric(horizontal: 10),
                      color: c.border,
                    ),
                  _GlobalThemeToggleButton(onTap: themeToggle.onToggle),
                ],
              ],
            ),
          ),
          if (bottom != null) ...[
            const SizedBox(height: 10),
            bottom!,
          ],
        ],
      ),
    );

    final isHeaderLoading = loading ||
        actions.any((w) => w is QingyaHeaderIconButton && w.loading);
    final reducedMotion = QingyaMotion.isReduced(context);

    final innerContent = showSidebarToggle
        ? headerBody
        : Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth),
              child: headerBody,
            ),
          );

    // 轻透吸顶页头：柔和半透明分层底色 + 顶部微高光边 + 绘制边界隔离，
    // 顶栏与滚动区垂直分栏不重叠，去掉无意义的实时离屏模糊以消除额外 GPU 渲染通道。
    final headerSurface = Container(
      decoration: BoxDecoration(
        color: c.scaffold.withValues(alpha: c.isDark ? 0.95 : 0.96),
        gradient: reducedMotion
            ? null
            : LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: c.isDark
                    ? [
                        Colors.white.withValues(alpha: 0.03),
                        Colors.transparent,
                      ]
                    : [
                        Colors.white.withValues(alpha: 0.52),
                        Colors.white.withValues(alpha: 0.0),
                      ],
              ),
        border: Border(
          top: BorderSide(
            color: c.isDark
                ? Colors.white.withValues(alpha: 0.05)
                : Colors.white.withValues(alpha: 0.65),
            width: 0.6,
          ),
          bottom: BorderSide(color: c.hairline),
        ),
      ),
      padding: EdgeInsets.only(top: topPad),
      child: innerContent,
    );

    final headerContainer = RepaintBoundary(child: headerSurface);

    // 桌面宽屏刷新时在顶栏底缘叠放 2px 细柔光进度线，零额外占高。
    if (!wide) return headerContainer;

    return Stack(
      children: [
        headerContainer,
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: IgnorePointer(
            child: _QingyaHeaderProgressLine(active: isHeaderLoading),
          ),
        ),
      ],
    );
  }
}

class _GlobalThemeToggleButton extends StatefulWidget {
  const _GlobalThemeToggleButton({required this.onTap});

  final QingyaThemeToggleCallback onTap;

  @override
  State<_GlobalThemeToggleButton> createState() =>
      _GlobalThemeToggleButtonState();
}

class _GlobalThemeToggleButtonState extends State<_GlobalThemeToggleButton> {
  bool _hovered = false;

  void _handleTap() {
    final box = context.findRenderObject() as RenderBox?;
    final origin = (box != null && box.hasSize)
        ? box.localToGlobal(box.size.center(Offset.zero))
        : null;
    widget.onTap(origin: origin);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final reduced = QingyaMotion.isReduced(context);
    final isDark = c.isDark;
    final tooltip = isDark ? '切换浅色外观' : '切换深色外观';

    final iconWidget = Icon(
      isDark ? Icons.light_mode_rounded : Icons.dark_mode_rounded,
      key: ValueKey(isDark),
      size: 17,
      color: _hovered ? c.textPrimary : c.textSecondary,
    );

    return Tooltip(
      message: tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: QingyaTapScale(
          onTap: _handleTap,
          pressedScale: 0.94,
          child: SizedBox(
            width: 34,
            height: 34,
            child: Material(
              color: _hovered
                  ? c.surfaceHover
                  : c.surfaceSubtle.withValues(alpha: isDark ? 0.72 : 0.78),
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              child: InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
                hoverColor: Colors.transparent,
                onTap: _handleTap,
                child: Center(
                  child: reduced
                      ? iconWidget
                      : AnimatedSwitcher(
                          duration: QingyaMotion.fast,
                          switchInCurve: QingyaMotion.enterCurve,
                          switchOutCurve: QingyaMotion.exitCurve,
                          transitionBuilder: (child, anim) => RotationTransition(
                            turns: Tween<double>(begin: 0.88, end: 1.0)
                                .animate(anim),
                            child: FadeTransition(
                              opacity: anim,
                              child: ScaleTransition(
                                scale: Tween<double>(begin: 0.82, end: 1.0)
                                    .animate(anim),
                                child: child,
                              ),
                            ),
                          ),
                          child: iconWidget,
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 桌面端顶栏底缘极细刷新进度线：
/// - 刷新中呈柔和光束滑行，静止时立即停表零额外开销
/// - 自动尊重系统「减少动态效果」设置（切换为柔和静态色线）
class _QingyaHeaderProgressLine extends StatefulWidget {
  const _QingyaHeaderProgressLine({required this.active});

  final bool active;

  @override
  State<_QingyaHeaderProgressLine> createState() =>
      _QingyaHeaderProgressLineState();
}

class _QingyaHeaderProgressLineState extends State<_QingyaHeaderProgressLine>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1350),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _QingyaHeaderProgressLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) {
      _syncTicker();
    }
  }

  void _syncTicker() {
    final disableAnim = QingyaMotion.isReduced(context);
    if (widget.active && !disableAnim) {
      if (!_controller.isAnimating) {
        _controller.repeat();
      }
    } else if (_controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disableAnim = QingyaMotion.isReduced(context);

    return AnimatedOpacity(
      opacity: widget.active ? 1.0 : 0.0,
      duration: disableAnim ? Duration.zero : const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      child: SizedBox(
        height: 2,
        width: double.infinity,
        child: disableAnim || !widget.active
            ? ColoredBox(
                color: c.primary.withValues(alpha: c.isDark ? 0.55 : 0.48),
              )
            : AnimatedBuilder(
                animation: _controller,
                builder: (context, _) {
                  final pos = -1.3 + _controller.value * 2.6;
                  return DecoratedBox(
                    decoration: BoxDecoration(
                      color: c.primary.withValues(alpha: c.isDark ? 0.16 : 0.12),
                      gradient: LinearGradient(
                        begin: Alignment(pos - 0.45, 0),
                        end: Alignment(pos + 0.45, 0),
                        colors: [
                          c.primary.withValues(alpha: 0.0),
                          c.primary.withValues(alpha: c.isDark ? 0.85 : 0.78),
                          c.primary.withValues(alpha: 0.0),
                        ],
                        stops: const [0.0, 0.5, 1.0],
                      ),
                    ),
                  );
                },
              ),
      ),
    );
  }
}

/// 顶栏左侧侧栏收起/展开面包屑图标按钮（极简线性侧栏轮廓）。
class _SidebarBreadcrumbToggle extends StatelessWidget {
  const _SidebarBreadcrumbToggle({
    required this.collapsed,
    required this.onTap,
  });

  final bool collapsed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Tooltip(
      message: collapsed ? '展开侧栏' : '收起侧栏',
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.xs + 2),
          hoverColor: c.surfaceSubtle,
          onTap: onTap,
          child: SizedBox(
            width: 32,
            height: 32,
            child: Center(
              child: CustomPaint(
                size: const Size(17, 15),
                painter: _SidebarTogglePainter(
                  strokeColor: c.textSecondary,
                  railFill: collapsed
                      ? Colors.transparent
                      : c.textSecondary.withValues(alpha: c.isDark ? 0.28 : 0.18),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarTogglePainter extends CustomPainter {
  const _SidebarTogglePainter({
    required this.strokeColor,
    required this.railFill,
  });

  final Color strokeColor;
  final Color railFill;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(0.75, 0.75, size.width - 1.5, size.height - 1.5);
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(3.2));
    final railX = rect.left + rect.width * 0.34;

    if (railFill.a > 0) {
      canvas.save();
      canvas.clipRRect(rrect);
      canvas.drawRect(
        Rect.fromLTRB(rect.left, rect.top, railX, rect.bottom),
        Paint()..color = railFill,
      );
      canvas.restore();
    }

    final stroke = Paint()
      ..color = strokeColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    canvas.drawRRect(rrect, stroke);
    canvas.drawLine(
      Offset(railX, rect.top),
      Offset(railX, rect.bottom),
      stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _SidebarTogglePainter oldDelegate) {
    return oldDelegate.strokeColor != strokeColor ||
        oldDelegate.railFill != railFill;
  }
}

/// 静默在线、断线提醒条：
/// - 连接正常时完全不占空间，仅断线时平滑浮现
/// - 桌面本地单机模式启动中展示柔和加载态，启动失败时提供一键「重试启动」
class QingyaDisconnectBanner extends StatelessWidget {
  const QingyaDisconnectBanner({
    super.key,
    required this.connected,
    this.error,
    this.onRetry,
    this.connection,
    this.onRetryLocalStart,
  });

  final bool connected;
  final String? error;
  final VoidCallback? onRetry;
  final ActiveConnection? connection;
  final VoidCallback? onRetryLocalStart;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disableAnim = QingyaMotion.isReduced(context);
    final conn = connection;

    Widget banner;
    if (conn != null && conn.isLocalMode && conn.isStarting) {
      banner = Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: c.primarySoft,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(color: c.primary.withValues(alpha: 0.20)),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: c.primary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  '正在启动本机服务…',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: c.primary,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else if (conn != null &&
        conn.isLocalMode &&
        (conn.error ?? '').trim().isNotEmpty) {
      final retryFn = onRetryLocalStart ??
          () => unawaited(DesktopMonitorController.instance.restart());
      banner = Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: c.confirmSoft,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(color: c.confirm.withValues(alpha: 0.22)),
          ),
          child: Row(
            children: [
              Icon(Icons.error_outline_rounded, size: 16, color: c.confirm),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  conn.error!.trim(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: c.confirm,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: retryFn,
                style: TextButton.styleFrom(
                  foregroundColor: c.confirm,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  minimumSize: const Size(0, 32),
                ),
                child: const Text('重试启动'),
              ),
            ],
          ),
        ),
      );
    } else {
      final hasErr = error != null && error!.trim().isNotEmpty;
      final show = !connected || hasErr;
      if (!show) {
        banner = const SizedBox.shrink();
      } else if (conn != null && conn.isLocalMode && !hasErr) {
        banner = Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: c.primarySoft,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.primary.withValues(alpha: 0.20)),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: c.primary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '正在连接本机服务…',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: c.primary,
                    ),
                  ),
                ),
                if (onRetry != null) ...[
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: onRetry,
                    style: TextButton.styleFrom(
                      foregroundColor: c.primary,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      minimumSize: const Size(0, 32),
                    ),
                    child: const Text('重试'),
                  ),
                ],
              ],
            ),
          ),
        );
      } else {
        banner = Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: c.confirmSoft,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.confirm.withValues(alpha: 0.22)),
            ),
            child: Row(
              children: [
                Icon(Icons.cloud_off_rounded, size: 16, color: c.confirm),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    hasErr ? error!.trim() : '服务连接已断开，正在等待恢复',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: c.confirm,
                    ),
                  ),
                ),
                if (onRetry != null) ...[
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: onRetry,
                    style: TextButton.styleFrom(
                      foregroundColor: c.confirm,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      minimumSize: const Size(0, 32),
                    ),
                    child: const Text('重试'),
                  ),
                ],
              ],
            ),
          ),
        );
      }
    }

    if (disableAnim) return banner;

    return AnimatedSize(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      child: banner,
    );
  }
}

/// 折叠式技术信息块：将路径、编号、诊断信息收纳到底部按需展开，保持日常页面清爽。
class QingyaCollapsibleSection extends StatefulWidget {
  const QingyaCollapsibleSection({
    super.key,
    required this.title,
    required this.child,
    this.initiallyExpanded = false,
  });

  final String title;
  final Widget child;
  final bool initiallyExpanded;

  @override
  State<QingyaCollapsibleSection> createState() =>
      _QingyaCollapsibleSectionState();
}

class _QingyaCollapsibleSectionState extends State<QingyaCollapsibleSection> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disableAnim = QingyaMotion.isReduced(context);
    final toggleDuration =
        disableAnim ? Duration.zero : const Duration(milliseconds: 180);
    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
        boxShadow: c.cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.title,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: c.textSecondary,
                      ),
                    ),
                  ),
                  AnimatedRotation(
                    turns: _expanded ? 0.5 : 0.0,
                    duration: toggleDuration,
                    curve: Curves.easeOutCubic,
                    child: Icon(
                      Icons.expand_more_rounded,
                      size: 18,
                      color: c.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (disableAnim)
            if (_expanded)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Divider(height: 1, color: c.divider),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                    child: widget.child,
                  ),
                ],
              )
            else
              const SizedBox.shrink()
          else
            AnimatedCrossFade(
              firstChild: const SizedBox.shrink(),
              secondChild: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Divider(height: 1, color: c.divider),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                    child: widget.child,
                  ),
                ],
              ),
              crossFadeState: _expanded
                  ? CrossFadeState.showSecond
                  : CrossFadeState.showFirst,
              duration: toggleDuration,
              sizeCurve: Curves.easeOutCubic,
            ),
        ],
      ),
    );
  }
}

/// 双端自适应弹层（纯净实底 + 现代细线性边框）：
/// - 手机端：圆角实底底部抽屉（带拖拽指示条，支持键盘避让与顺滑下拉关闭）
/// - 桌面端：利落居中弹窗
Future<T?> showQingyaAdaptiveSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  double desktopMaxWidth = 540,
  double mobileHeightFactor = 0.88,
  bool expandMobileHeight = false,
}) {
  final wide = isWideLayout(context);
  final disableAnim = QingyaMotion.isReduced(context);
  if (wide) {
    final barrierLabel =
        MaterialLocalizations.of(context).modalBarrierDismissLabel;
    return showGeneralDialog<T>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: true,
      barrierLabel: barrierLabel,
      barrierColor: Colors.black.withValues(alpha: 0.34),
      transitionDuration: disableAnim ? Duration.zero : QingyaMotion.fast,
      pageBuilder: (ctx, _, __) {
        final c = ctx.qingya;
        return Dialog(
          backgroundColor: Colors.transparent,
          elevation: 0,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 24,
            vertical: 32,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: desktopMaxWidth,
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.84,
            ),
            child: Container(
              decoration: BoxDecoration(
                color: c.cardElevated,
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                border: Border.all(color: c.hairline),
                boxShadow: c.floatingShadow,
              ),
              clipBehavior: Clip.antiAlias,
              child: builder(ctx),
            ),
          ),
        );
      },
      transitionBuilder: (_, animation, __, child) {
        if (disableAnim) return child;
        return FadeScaleTransition(
          animation: animation,
          child: child,
        );
      },
    );
  }

  return showModalBottomSheet<T>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black.withValues(alpha: 0.36),
    sheetAnimationStyle: AnimationStyle(
      duration: disableAnim ? Duration.zero : const Duration(milliseconds: 260),
      reverseDuration:
          disableAnim ? Duration.zero : const Duration(milliseconds: 200),
    ),
    builder: (ctx) {
      final c = ctx.qingya;
      final bottomInset = MediaQuery.viewInsetsOf(ctx).bottom;
      final sheet = Container(
        decoration: BoxDecoration(
          color: c.cardElevated,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(QingyaRadius.lg),
          ),
          border: Border(top: BorderSide(color: c.hairline)),
          boxShadow: c.floatingShadow,
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize:
                expandMobileHeight ? MainAxisSize.max : MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部拖拽指示条
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(top: 10, bottom: 6),
                  decoration: BoxDecoration(
                    color: c.textTertiary.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  ),
                ),
              ),
              if (expandMobileHeight)
                Expanded(child: builder(ctx))
              else
                Flexible(child: builder(ctx)),
            ],
          ),
        ),
      );

      return Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: expandMobileHeight
            ? FractionallySizedBox(
                heightFactor: mobileHeightFactor,
                child: sheet,
              )
            : ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * mobileHeightFactor,
                ),
                child: sheet,
              ),
      );
    },
  );
}
