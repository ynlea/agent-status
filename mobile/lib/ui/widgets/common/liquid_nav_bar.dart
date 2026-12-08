import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../theme/qingya_theme.dart';

/// 手机端滚动页底部安全留白（确保最后一项能完整滚出悬浮毛玻璃底栏上方）。
const double kFloatingDockClearance = 84.0;

class LiquidNavItem {
  const LiquidNavItem({
    required this.label,
    required this.icon,
    required this.activeIcon,
    this.badgeCount = 0,
    this.badgeColor,
  });

  final String label;
  final IconData icon;
  final IconData activeIcon;
  final int badgeCount;
  final Color? badgeColor;
}

/// 手机端悬浮液态毛玻璃胶囊底栏：
/// - 4 项超宽留白入口 + 高斯模糊玻璃壳 + 顶部微高光边与弥散阴影
/// - 选中胶囊具备液态弹性拉伸滑移（点击切换与手指横向滑动均平滑形变落位）
class LiquidGlassNavBar extends StatefulWidget {
  const LiquidGlassNavBar({
    super.key,
    required this.items,
    required this.currentIndex,
    required this.onTap,
  });

  final List<LiquidNavItem> items;
  final int currentIndex;
  final ValueChanged<int> onTap;

  @override
  State<LiquidGlassNavBar> createState() => _LiquidGlassNavBarState();
}

class _LiquidGlassNavBarState extends State<LiquidGlassNavBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  double _fromPos = 0;
  double _toPos = 0;
  bool _dragging = false;
  double _dragPos = 0;
  int _lastHapticIdx = 0;

  @override
  void initState() {
    super.initState();
    _fromPos = widget.currentIndex.toDouble();
    _toPos = widget.currentIndex.toDouble();
    _dragPos = _toPos;
    _lastHapticIdx = widget.currentIndex;
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
      value: 1.0,
    );
  }

  @override
  void didUpdateWidget(covariant LiquidGlassNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.currentIndex != widget.currentIndex && !_dragging) {
      _animateTo(widget.currentIndex.toDouble());
    }
  }

  void _animateTo(double target) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
      _fromPos = target;
      _toPos = target;
      _controller.value = 1.0;
      return;
    }
    _fromPos = _currentPos();
    _toPos = target;
    _controller.forward(from: 0.0);
  }

  double _currentPos() {
    if (_dragging) return _dragPos;
    final t = Curves.easeOutBack.transform(_controller.value.clamp(0.0, 1.0));
    return lerpDouble(_fromPos, _toPos, t) ?? _toPos;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handleDragStart(DragStartDetails details, double trackWidth) {
    final count = widget.items.length;
    if (count <= 1 || trackWidth <= 0) return;
    final slotW = trackWidth / count;
    final raw = (details.localPosition.dx / slotW - 0.5)
        .clamp(0.0, (count - 1).toDouble());
    setState(() {
      _dragging = true;
      _dragPos = raw;
      _lastHapticIdx = raw.round();
    });
  }

  void _handleDragUpdate(DragUpdateDetails details, double trackWidth) {
    final count = widget.items.length;
    if (count <= 1 || trackWidth <= 0) return;
    final slotW = trackWidth / count;
    final raw = (details.localPosition.dx / slotW - 0.5)
        .clamp(0.0, (count - 1).toDouble());
    final nearest = raw.round();
    if (nearest != _lastHapticIdx) {
      _lastHapticIdx = nearest;
      HapticFeedback.selectionClick();
    }
    setState(() => _dragPos = raw);
  }

  void _handleDragEnd(DragEndDetails details) {
    if (!_dragging) return;
    final target = _dragPos.round().clamp(0, widget.items.length - 1);
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    setState(() {
      _dragging = false;
      _fromPos = disableAnim ? target.toDouble() : _dragPos;
      _toPos = target.toDouble();
    });
    if (disableAnim) {
      _controller.stop();
      _controller.value = 1.0;
    } else {
      _controller.forward(from: 0.0);
    }
    if (target != widget.currentIndex) {
      widget.onTap(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final count = widget.items.length;

    return RepaintBoundary(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          28,
          0,
          28,
          math.max(10.0, bottomInset + 4.0),
        ),
        child: Center(
          heightFactor: 1.0,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 316),
            child: Container(
              height: 52,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
                boxShadow: c.floatingShadow,
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
                child: BackdropFilter(
                  filter: ImageFilter.blur(
                    sigmaX: 16,
                    sigmaY: 16,
                    tileMode: TileMode.clamp,
                  ),
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    color: c.isDark
                        ? c.glass.withValues(alpha: 0.80)
                        : c.glass.withValues(alpha: 0.84),
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: c.isDark
                          ? [
                              Colors.white.withValues(alpha: 0.10),
                              Colors.white.withValues(alpha: 0.02),
                            ]
                          : [
                              Colors.white.withValues(alpha: 0.72),
                              Colors.white.withValues(alpha: 0.30),
                            ],
                    ),
                    border: Border.all(
                      color: c.isDark
                          ? Colors.white.withValues(alpha: 0.16)
                          : Colors.white.withValues(alpha: 0.85),
                      width: 1.0,
                    ),
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final trackW = constraints.maxWidth;
                      final trackH = constraints.maxHeight;
                      final slotW = count > 0 ? trackW / count : trackW;

                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onHorizontalDragStart: (d) =>
                            _handleDragStart(d, trackW),
                        onHorizontalDragUpdate: (d) =>
                            _handleDragUpdate(d, trackW),
                        onHorizontalDragEnd: _handleDragEnd,
                        onHorizontalDragCancel: () {
                          if (_dragging) {
                            setState(() => _dragging = false);
                            _animateTo(widget.currentIndex.toDouble());
                          }
                        },
                        child: AnimatedBuilder(
                          animation: _controller,
                          builder: (context, _) {
                            final pos = _currentPos();
                            final travel = (_toPos - _fromPos).abs();
                            // 液态形变包络：切换中段轻柔拉伸宽度、微压高度，模拟液滴张力
                            final double stretch;
                            if (disableAnim) {
                              stretch = 0.0;
                            } else if (_dragging) {
                              stretch = 0.12;
                            } else if (travel > 0.01) {
                              final env =
                                  math.sin(_controller.value * math.pi);
                              stretch =
                                  (env * (0.16 + 0.08 * travel.clamp(1.0, 3.0)))
                                      .clamp(0.0, 0.34);
                            } else {
                              stretch = 0.0;
                            }

                            final pillW = (slotW * (1.0 + stretch))
                                .clamp(slotW, trackW)
                                .toDouble();
                            final pillH = trackH - (stretch * 12.0);
                            final centerX = (pos + 0.5) * slotW;
                            final left = (centerX - pillW / 2)
                                .clamp(0.0, math.max(0.0, trackW - pillW))
                                .toDouble();
                            final top = (trackH - pillH) / 2;

                            return Stack(
                              children: [
                                // 液态毛玻璃高光指示胶囊
                                Positioned(
                                  left: left,
                                  top: top,
                                  width: pillW,
                                  height: pillH,
                                  child: IgnorePointer(
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(
                                          QingyaRadius.pill,
                                        ),
                                        gradient: LinearGradient(
                                          begin: Alignment.topCenter,
                                          end: Alignment.bottomCenter,
                                          colors: c.isDark
                                              ? [
                                                  Colors.white.withValues(
                                                    alpha: 0.20,
                                                  ),
                                                  Colors.white.withValues(
                                                    alpha: 0.10,
                                                  ),
                                                ]
                                              : [
                                                  Colors.white.withValues(
                                                    alpha: 0.96,
                                                  ),
                                                  Colors.white.withValues(
                                                    alpha: 0.78,
                                                  ),
                                                ],
                                        ),
                                        border: Border.all(
                                          color: c.isDark
                                              ? Colors.white.withValues(
                                                  alpha: 0.22,
                                                )
                                              : Colors.white.withValues(
                                                  alpha: 0.95,
                                                ),
                                          width: 0.9,
                                        ),
                                        boxShadow: c.isDark
                                            ? [
                                                BoxShadow(
                                                  color: Colors.black
                                                      .withValues(alpha: 0.28),
                                                  blurRadius: 10,
                                                  offset: const Offset(0, 3),
                                                ),
                                              ]
                                            : [
                                                BoxShadow(
                                                  color: c.shadowStrong,
                                                  blurRadius: 12,
                                                  spreadRadius: -2,
                                                  offset: const Offset(0, 4),
                                                ),
                                              ],
                                      ),
                                    ),
                                  ),
                                ),
                                // 4 项导航内容
                                Row(
                                  children: [
                                    for (var i = 0; i < count; i++)
                                      _LiquidNavSlot(
                                        item: widget.items[i],
                                        proximity:
                                            (1.0 - (pos - i).abs()).clamp(
                                          0.0,
                                          1.0,
                                        ),
                                        selected: i == widget.currentIndex,
                                        onTap: () {
                                          HapticFeedback.selectionClick();
                                          widget.onTap(i);
                                        },
                                      ),
                                  ],
                                ),
                              ],
                            );
                          },
                        ),
                      );
                    },
                  ),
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

class _LiquidNavSlot extends StatelessWidget {
  const _LiquidNavSlot({
    required this.item,
    required this.proximity,
    required this.selected,
    required this.onTap,
  });

  final LiquidNavItem item;
  final double proximity;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    final fg = Color.lerp(c.navInactive, c.textPrimary, proximity)!;
    final scale = disableAnim ? 1.0 : 1.0 + 0.08 * proximity;

    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox.expand(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Transform.scale(
                    scale: scale,
                    child: Icon(
                      proximity > 0.5 ? item.activeIcon : item.icon,
                      size: 18.5,
                      color: fg,
                    ),
                  ),
                  if (item.badgeCount > 0)
                    Positioned(
                      right: -5,
                      top: -2,
                      child: Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: item.badgeColor ?? c.confirm,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: c.isDark ? c.card : Colors.white,
                            width: 1.3,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight:
                      selected ? FontWeight.w600 : FontWeight.w500,
                  color: fg,
                  height: 1.05,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
