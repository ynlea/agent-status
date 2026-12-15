import 'dart:async';

import 'package:animations/animations.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:motor/motor.dart';

import '../ui/shell/responsive_layout.dart';
import 'qingya_theme.dart';

/// 轻芽全站统一动效令牌（苹果 + Linear 克制利落气质）：
/// - 短促顺滑、低过冲微弹性、长时间盯监控不累眼
/// - 统一收口应用内「精简动效」与系统「减弱动态效果」判定
class QingyaMotion {
  QingyaMotion._();

  // ── 时长令牌 ──
  static const Duration micro = Duration(milliseconds: 110);
  static const Duration fast = Duration(milliseconds: 160);
  static const Duration standard = Duration(milliseconds: 220);
  static const Duration emphasis = Duration(milliseconds: 280);
  static const Duration progress = Duration(milliseconds: 360);
  static const Duration staggerStep = Duration(milliseconds: 28);
  static const int maxStaggerItems = 8;

  // ── 呼吸与加载节奏 ──
  static const Duration breathePulse = Duration(milliseconds: 1350);
  static const Duration breatheRest = Duration(milliseconds: 1050);
  static const Duration shimmerPeriod = Duration(milliseconds: 1450);

  // ── 持续环境动效分层帧预算（高刷屏不空转，交互瞬间仍走原生刷新率） ──
  /// 前台聚焦时的常驻环境流光/路由帧间隔（约 30 FPS）。
  static const Duration ambientFrameInterval = Duration(milliseconds: 33);

  /// 桌面窗口可见但失焦时的常驻环境动效帧间隔（约 10 FPS）。
  static const Duration unfocusedFrameInterval = Duration(milliseconds: 100);

  /// 灵动岛微光/芽标等轻呼吸循环帧间隔（约 20 FPS）。
  static const Duration islandLoopFrameInterval = Duration(milliseconds: 50);

  // ── 曲线令牌 ──
  static const Curve enterCurve = Curves.easeOutCubic;
  static const Curve exitCurve = Curves.easeInCubic;
  static const Curve standardCurve = Curves.easeInOutCubic;

  // ── Motor 物理弹簧预设（克制低过冲，自动精准收尾） ──
  /// 桌面侧栏选中滑块、分段切换滑块等利落跟手交互。
  static const Motion springSnappy = CupertinoMotion.snappy(
    duration: Duration(milliseconds: 270),
    snapToEnd: true,
  );

  /// 灵动岛展开收起、进度条、柔和位移等顺滑无过冲交互。
  static const Motion springSmooth = CupertinoMotion.smooth(
    duration: Duration(milliseconds: 290),
    snapToEnd: true,
  );

  /// 按钮与卡片按压缩放回弹，可随时打断衔接。
  static const Motion springTap = CupertinoMotion.interactive(
    duration: Duration(milliseconds: 170),
    snapToEnd: true,
  );

  /// 悬停与轻态微反馈。
  static const Motion springHover = CupertinoMotion.smooth(
    duration: Duration(milliseconds: 180),
    snapToEnd: true,
  );

  /// 统一判定当前上下文是否启用「精简动效」（应用内开关 || 系统减弱动态效果）。
  static bool isReduced(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return true;
    return QingyaMotionScope.maybeOf(context)?.reducedMotion ?? false;
  }

  /// 非订阅即时读取当前是否处于「精简动效」（用于回调或定时器）。
  static bool isReducedNow(BuildContext context) {
    final mq = context.getInheritedWidgetOfExactType<MediaQuery>();
    if (mq?.data.disableAnimations ?? false) return true;
    final scope = context.getInheritedWidgetOfExactType<QingyaMotionScope>();
    return scope?.reducedMotion ?? false;
  }

  /// 按精简动效状态收敛时长。
  static Duration duration(BuildContext context, Duration normal) {
    return isReduced(context) ? Duration.zero : normal;
  }
}

/// 应用内动效策略作用域：由 [QingyaApp] 注入，与系统「减弱动态效果」联动生效。
class QingyaMotionScope extends InheritedWidget {
  const QingyaMotionScope({
    super.key,
    required this.reducedMotion,
    required super.child,
  });

  final bool reducedMotion;

  static QingyaMotionScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<QingyaMotionScope>();
  }

  @override
  bool updateShouldNotify(covariant QingyaMotionScope oldWidget) {
    return reducedMotion != oldWidget.reducedMotion;
  }
}

/// 轻盈首屏 / 筛选入场编排（基于 `flutter_animate` 效果管线）：
/// - 仅在首次挂载时播放极轻淡入 + 极微幅上浮（默认 6px），后台实时推送重建绝不重播
/// - 长列表仅对前 [QingyaMotion.maxStaggerItems] 项做克制错峰，超出后直接静态直出
/// - 开启精简动效时完全跳过动画包装，零额外开销
class QingyaEntrance extends StatefulWidget {
  const QingyaEntrance({
    super.key,
    required this.child,
    this.index = 0,
    this.offsetY = 6.0,
    this.duration = QingyaMotion.standard,
    this.stagger = QingyaMotion.staggerStep,
    this.enabled = true,
  });

  final Widget child;
  final int index;
  final double offsetY;
  final Duration duration;
  final Duration stagger;
  final bool enabled;

  @override
  State<QingyaEntrance> createState() => _QingyaEntranceState();
}

class _QingyaEntranceState extends State<QingyaEntrance>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  late List<EffectEntry> _entries;
  bool _initialized = false;
  bool _bypass = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = QingyaMotion.isReduced(context);
    final shouldBypass = !widget.enabled ||
        reduced ||
        widget.index >= QingyaMotion.maxStaggerItems;

    if (!_initialized) {
      _initialized = true;
      _bypass = shouldBypass;
      if (!_bypass) {
        final safeIndex = widget.index.clamp(0, QingyaMotion.maxStaggerItems - 1);
        final delay = widget.stagger * safeIndex;
        final total = delay + widget.duration;
        final owner = Animate(
          autoPlay: false,
          effects: [
            FadeEffect(
              delay: delay,
              duration: widget.duration,
              curve: QingyaMotion.enterCurve,
              begin: 0.0,
              end: 1.0,
            ),
            if (widget.offsetY != 0)
              MoveEffect(
                delay: delay,
                duration: widget.duration,
                curve: QingyaMotion.enterCurve,
                begin: Offset(0, widget.offsetY),
                end: Offset.zero,
              ),
          ],
          child: widget.child,
        );
        _entries = [
          EffectEntry(
            effect: FadeEffect(
              delay: delay,
              duration: widget.duration,
              curve: QingyaMotion.enterCurve,
              begin: 0.0,
              end: 1.0,
            ),
            delay: delay,
            duration: widget.duration,
            curve: QingyaMotion.enterCurve,
            owner: owner,
          ),
          if (widget.offsetY != 0)
            EffectEntry(
              effect: MoveEffect(
                delay: delay,
                duration: widget.duration,
                curve: QingyaMotion.enterCurve,
                begin: Offset(0, widget.offsetY),
                end: Offset.zero,
              ),
              delay: delay,
              duration: widget.duration,
              curve: QingyaMotion.enterCurve,
              owner: owner,
            ),
        ];
        _controller = AnimationController(vsync: this, duration: total);
        unawaited(_controller!.forward(from: 0.0));
      }
      return;
    }

    if (reduced && !_bypass) {
      _controller?.stop();
      _controller?.value = 1.0;
      _bypass = true;
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _controller;
    if (_bypass || ctrl == null || QingyaMotion.isReduced(context)) {
      return widget.child;
    }
    Widget built = widget.child;
    for (final entry in _entries) {
      built = entry.effect.build(context, built, ctrl, entry);
    }
    return built;
  }
}

/// 官方 `animations` 淡穿转场切换容器（骨架切真实数据、空状态与筛选结果切换）：
/// - 透明填底避免背景闪白/闪灰
/// - 支持顶部对齐，避免高度变化时居中跳动
/// - 开启精简动效时立即直出，不挂载额外动画壳
class QingyaFadeThroughSwitcher extends StatelessWidget {
  const QingyaFadeThroughSwitcher({
    super.key,
    required this.child,
    this.duration = QingyaMotion.standard,
    this.alignment = Alignment.topCenter,
  });

  final Widget child;
  final Duration duration;
  final AlignmentGeometry alignment;

  @override
  Widget build(BuildContext context) {
    if (QingyaMotion.isReduced(context)) {
      return child;
    }
    return PageTransitionSwitcher(
      duration: duration,
      layoutBuilder: (entries) => Stack(
        alignment: alignment,
        children: entries,
      ),
      transitionBuilder: (child, primaryAnimation, secondaryAnimation) {
        return FadeThroughTransition(
          animation: primaryAnimation,
          secondaryAnimation: secondaryAnimation,
          fillColor: Colors.transparent,
          child: child,
        );
      },
      child: child,
    );
  }
}

/// 官方 `animations` 共享轴空间转场切换容器（右侧详情抽屉多级下钻、次级页签切换）：
/// - [reverse] 为 true 时反向滑回，清晰表达层级进退关系
/// - 开启精简动效时立即切换零位移
class QingyaSharedAxisSwitcher extends StatelessWidget {
  const QingyaSharedAxisSwitcher({
    super.key,
    required this.child,
    this.transitionType = SharedAxisTransitionType.horizontal,
    this.reverse = false,
    this.duration = QingyaMotion.standard,
    this.alignment = Alignment.topCenter,
    this.fillAvailableSpace = false,
  });

  final Widget child;
  final SharedAxisTransitionType transitionType;
  final bool reverse;
  final Duration duration;
  final AlignmentGeometry alignment;
  final bool fillAvailableSpace;

  @override
  Widget build(BuildContext context) {
    if (QingyaMotion.isReduced(context)) {
      return child;
    }
    return PageTransitionSwitcher(
      duration: duration,
      reverse: reverse,
      layoutBuilder: (entries) => Stack(
        alignment: alignment,
        fit: fillAvailableSpace ? StackFit.expand : StackFit.loose,
        children: entries,
      ),
      transitionBuilder: (child, primaryAnimation, secondaryAnimation) {
        return SharedAxisTransition(
          animation: primaryAnimation,
          secondaryAnimation: secondaryAnimation,
          transitionType: transitionType,
          fillColor: Colors.transparent,
          child: child,
        );
      },
      child: child,
    );
  }
}

/// 克制柔和的实时状态呼吸圆点（用于运行中与待确认状态）：
/// - 采用「轻呼轻吸 + 平静间歇」节奏，长盯监控不晃眼
/// - 开启精简动效、分支离屏或 Ticker 停用时立即停表零开销
class QingyaBreathingDot extends StatefulWidget {
  const QingyaBreathingDot({
    super.key,
    required this.color,
    this.size = 7.0,
    this.breathing = true,
  });

  final Color color;
  final double size;
  final bool breathing;

  @override
  State<QingyaBreathingDot> createState() => _QingyaBreathingDotState();
}

class _QingyaBreathingDotState extends State<QingyaBreathingDot>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  Timer? _restTimer;
  bool _breathingActive = false;

  bool get _shouldBreathe {
    if (!widget.breathing) return false;
    if (QingyaMotion.isReduced(context)) return false;
    if (!ShellBranchScope.isVisibleOf(context)) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    return true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncBreathing();
  }

  @override
  void didUpdateWidget(covariant QingyaBreathingDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.breathing != widget.breathing) {
      _syncBreathing();
    }
  }

  void _syncBreathing() {
    if (_shouldBreathe) {
      _breathingActive = true;
      final ctrl = _controller ??= AnimationController(
        vsync: this,
        duration: QingyaMotion.breathePulse,
      )..addStatusListener(_handleStatus);
      if (!ctrl.isAnimating && _restTimer == null) {
        unawaited(ctrl.forward(from: 0.0));
      }
    } else {
      _pauseBreathing();
    }
  }

  void _handleStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed || !mounted) return;
    _restTimer?.cancel();
    _restTimer = Timer(QingyaMotion.breatheRest, () {
      _restTimer = null;
      if (!mounted) return;
      if (QingyaMotion.isReducedNow(context) ||
          !ShellBranchScope.isVisibleNow(context) ||
          !widget.breathing) {
        _pauseBreathing();
        return;
      }
      final ctrl = _controller;
      if (ctrl != null && !ctrl.isAnimating) {
        unawaited(ctrl.forward(from: 0.0));
      }
    });
  }

  void _pauseBreathing() {
    _breathingActive = false;
    _restTimer?.cancel();
    _restTimer = null;
    final ctrl = _controller;
    if (ctrl != null) {
      ctrl.stop();
      ctrl.value = 0.0;
    }
  }

  @override
  void dispose() {
    _restTimer?.cancel();
    _restTimer = null;
    final ctrl = _controller;
    if (ctrl != null) {
      ctrl.removeStatusListener(_handleStatus);
      ctrl.dispose();
      _controller = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _controller;
    final haloExtent = widget.size * 2.25;

    final core = Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        color: widget.color,
        shape: BoxShape.circle,
        boxShadow: widget.breathing
            ? [
                BoxShadow(
                  color: widget.color.withValues(alpha: 0.36),
                  blurRadius: 4,
                  spreadRadius: 0.3,
                ),
              ]
            : null,
      ),
    );

    if (!_breathingActive ||
        ctrl == null ||
        !widget.breathing ||
        QingyaMotion.isReduced(context)) {
      return SizedBox(
        width: widget.size,
        height: widget.size,
        child: Center(child: core),
      );
    }

    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          Positioned(
            width: haloExtent,
            height: haloExtent,
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: ctrl,
                builder: (context, _) {
                  final raw = ctrl.value.clamp(0.0, 1.0);
                  // 前半段柔和扩张，后半段淡出回落，呈现克制的环形呼吸光晕
                  final eased = Curves.easeOutCubic.transform(raw);
                  final scale = 0.48 + 0.52 * eased;
                  final opacity = (1.0 - raw) * 0.34;
                  if (opacity <= 0.005) return const SizedBox.shrink();
                  return Transform.scale(
                    scale: scale,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: widget.color.withValues(alpha: opacity),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          core,
        ],
      ),
    );
  }
}

/// 平滑展开与插值进度/占比条（基于 `motor` 顺滑弹簧）：
/// - 首次出现时从 0 平滑展开，数值变化时自然插值衔接
/// - 开启精简动效时立即定格到目标比例
class QingyaProgressBar extends StatelessWidget {
  const QingyaProgressBar({
    super.key,
    required this.value,
    required this.color,
    this.trackColor,
    this.height = 4.0,
    this.borderRadius,
    this.animateFromZero = true,
    this.minVisibleFraction = 0.0,
  });

  final double value;
  final Color color;
  final Color? trackColor;
  final double height;
  final BorderRadius? borderRadius;
  final bool animateFromZero;
  final double minVisibleFraction;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final reduced = QingyaMotion.isReduced(context);
    final clamped = value.clamp(0.0, 1.0);
    final target = (clamped > 0 && minVisibleFraction > 0)
        ? clamped.clamp(minVisibleFraction, 1.0)
        : clamped;
    final radius = borderRadius ?? BorderRadius.circular(QingyaRadius.pill);
    final bg = trackColor ?? c.surfaceSubtle;

    Widget buildBar(double ratio) {
      return ClipRRect(
        borderRadius: radius,
        child: SizedBox(
          height: height,
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: bg),
              Align(
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: ratio.clamp(0.0, 1.0),
                  heightFactor: 1.0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: color,
                      borderRadius: radius,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (reduced) {
      return buildBar(target);
    }

    return SingleMotionBuilder(
      motion: QingyaMotion.springSmooth,
      from: animateFromZero ? 0.0 : null,
      value: target,
      active: !reduced,
      builder: (context, animatedRatio, _) => buildBar(animatedRatio),
    );
  }
}

/// 节流循环时钟：为常驻呼吸、微光与状态小芽提供固定低帧率上限（默认 20 FPS），
/// 避免高刷显示器（120Hz–240Hz）在静置监测期间无意义满帧重绘。
class QingyaThrottledLoop extends ChangeNotifier
    implements ValueListenable<double> {
  QingyaThrottledLoop({
    required TickerProvider vsync,
    required Duration period,
    Duration minFrameInterval = QingyaMotion.islandLoopFrameInterval,
    this.reverse = false,
    double initialValue = 0.0,
  })  : _period = period,
        _minFrameInterval = minFrameInterval,
        _value = initialValue.clamp(0.0, 1.0),
        _cyclePhase = initialValue.clamp(0.0, 1.0) {
    _ticker = vsync.createTicker(_handleTick);
  }

  late final Ticker _ticker;
  Duration _period;
  Duration _minFrameInterval;
  final bool reverse;

  Duration? _lastRenderedElapsed;
  double _cyclePhase;
  double _value;
  bool _disposed = false;

  @override
  double get value => _value;

  bool get isAnimating => _ticker.isActive;

  set period(Duration next) {
    if (next <= Duration.zero) return;
    _period = next;
  }

  set minFrameInterval(Duration next) {
    if (next < Duration.zero) return;
    _minFrameInterval = next;
  }

  void start() {
    if (_disposed || _ticker.isActive) return;
    _lastRenderedElapsed = null;
    _ticker.start();
  }

  void stop({double? resetValue}) {
    if (_disposed) return;
    if (_ticker.isActive) {
      _ticker.stop();
    }
    _lastRenderedElapsed = null;
    if (resetValue != null) {
      final clamped = resetValue.clamp(0.0, 1.0);
      if (_value != clamped) {
        _value = clamped;
        _cyclePhase = clamped;
        notifyListeners();
      }
    }
  }

  void _handleTick(Duration elapsed) {
    if (_disposed) return;
    final prev = _lastRenderedElapsed;
    if (prev == null) {
      _lastRenderedElapsed = elapsed;
      return;
    }
    final dt = elapsed - prev;
    if (dt < _minFrameInterval) return;
    _lastRenderedElapsed = elapsed;

    final periodUs = _period.inMicroseconds;
    if (periodUs <= 0) return;
    final clampedUs = dt.inMicroseconds.clamp(0, 120000);
    if (reverse) {
      // 往复周期总时长为 2 * period，前半段 0->1，后半段 1->0。
      _cyclePhase = (_cyclePhase + clampedUs / (periodUs * 2.0)) % 1.0;
      _value = _cyclePhase <= 0.5
          ? (_cyclePhase * 2.0)
          : ((1.0 - _cyclePhase) * 2.0);
    } else {
      _cyclePhase = (_cyclePhase + clampedUs / periodUs) % 1.0;
      _value = _cyclePhase;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _ticker.dispose();
    super.dispose();
  }
}
