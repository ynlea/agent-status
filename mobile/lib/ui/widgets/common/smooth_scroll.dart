import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import '../../../theme/qingya_motion.dart';

/// 跨端统一滚动物理：
/// - 触屏与 macOS 保持丝滑的弹性惯性（iOS 级减速率）
/// - Windows / Linux / Web 桌面搭配轻量滚轮插值，边沿干净无回弹抖动
ScrollPhysics qingyaScrollPhysics({bool alwaysScrollable = false}) {
  final useBouncing = !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.android);
  final ScrollPhysics base = useBouncing
      ? const BouncingScrollPhysics(
          decelerationRate: ScrollDecelerationRate.normal,
        )
      : const ClampingScrollPhysics();
  return alwaysScrollable
      ? AlwaysScrollableScrollPhysics(parent: base)
      : base;
}

/// 列表默认预渲染缓存高度，避免快速滑动时卡片/图表临时构建引发掉帧。
const double kQingyaScrollCacheExtent = 640.0;

/// 全站统一滚动行为：
/// - 桌面端仅为纵向滚动提供细窄自动隐藏滚动条，横向标签条不干扰视觉
/// - 移除冗余的 Material 拉伸/水波越界遮罩，保持干净通透观感
class QingyaScrollBehavior extends MaterialScrollBehavior {
  const QingyaScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const <PointerDeviceKind>{
        PointerDeviceKind.touch,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
        PointerDeviceKind.invertedStylus,
      };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    return qingyaScrollPhysics();
  }

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    return child;
  }

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    final isVertical = details.direction == AxisDirection.down ||
        details.direction == AxisDirection.up;
    if (!isVertical) return child;
    final platform = getPlatform(context);
    final showDesktopBar = kIsWeb ||
        platform == TargetPlatform.windows ||
        platform == TargetPlatform.linux ||
        platform == TargetPlatform.macOS;
    if (!showDesktopBar) return child;
    return Scrollbar(
      controller: details.controller,
      child: child,
    );
  }
}

/// 跨端滚动控制器：
/// - 触屏、macOS 与高精度触控板直接透传原生滚动
/// - Windows / Linux / Web 离散鼠标滚轮使用短时间常数平滑插值，兼顾跟手与流畅，反向立即切向无拖尾
class QingyaScrollController extends ScrollController {
  QingyaScrollController({
    super.initialScrollOffset,
    super.keepScrollOffset,
    super.debugLabel,
  });

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _QingyaScrollPosition(
      physics: physics,
      context: context,
      initialPixels: initialScrollOffset,
      keepScrollOffset: keepScrollOffset,
      oldPosition: oldPosition,
      debugLabel: debugLabel,
    );
  }
}

class _QingyaScrollPosition extends ScrollPositionWithSingleContext {
  _QingyaScrollPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  @override
  void pointerScroll(double delta) {
    if (delta == 0.0 || !hasContentDimensions || !hasPixels) {
      super.pointerScroll(delta);
      return;
    }

    final ctx = context.notificationContext;
    final disableAnim = ctx != null && QingyaMotion.isReducedNow(ctx);
    final nativeSmoothPlatform = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.android);

    // 触控板高频小位移、原生惯性平台与精简动效场景直接透传原生滚动。
    if (disableAnim || nativeSmoothPlatform || delta.abs() < 16.0) {
      super.pointerScroll(delta);
      return;
    }

    final currentActivity = activity;
    final bool reversing = currentActivity is _SmoothWheelScrollActivity &&
        (currentActivity.targetPixels - pixels) * delta < 0;
    final double baseTarget =
        (currentActivity is _SmoothWheelScrollActivity && !reversing)
            ? currentActivity.targetPixels
            : pixels;
    final double nextTarget =
        (baseTarget + delta).clamp(minScrollExtent, maxScrollExtent).toDouble();

    if (currentActivity is _SmoothWheelScrollActivity) {
      updateUserScrollDirection(
        -delta > 0.0 ? ScrollDirection.forward : ScrollDirection.reverse,
      );
      currentActivity.updateTarget(nextTarget);
      return;
    }

    if ((nextTarget - pixels).abs() < 0.5) {
      return;
    }

    updateUserScrollDirection(
      -delta > 0.0 ? ScrollDirection.forward : ScrollDirection.reverse,
    );
    beginActivity(
      _SmoothWheelScrollActivity(
        this,
        targetPixels: nextTarget,
        vsync: context.vsync,
      ),
    );
  }
}

/// 帧率无关短尾平滑滚轮活动（适配 60Hz–240Hz，约 110ms 内利落落位，可随时被拖拽或点击打断）。
class _SmoothWheelScrollActivity extends ScrollActivity {
  _SmoothWheelScrollActivity(
    _QingyaScrollPosition super.delegate, {
    required double targetPixels,
    required TickerProvider vsync,
  })  : _position = delegate,
        _targetPixels = targetPixels {
    _ticker = vsync.createTicker(_tick)..start();
  }

  static const double _tauSeconds = 0.032;
  static const double _settleEpsilon = 0.85;

  final _QingyaScrollPosition _position;
  late final Ticker _ticker;
  double _targetPixels;
  Duration _lastElapsed = Duration.zero;
  double _velocity = 0.0;
  bool _disposed = false;

  double get targetPixels => _targetPixels;

  void updateTarget(double nextTarget) {
    _targetPixels = nextTarget;
  }

  void _tick(Duration elapsed) {
    if (_disposed || !_position.hasContentDimensions || !_position.hasPixels) {
      return;
    }
    final double dt = _lastElapsed == Duration.zero
        ? (1.0 / 60.0)
        : ((elapsed - _lastElapsed).inMicroseconds / 1000000.0)
            .clamp(0.001, 0.05);
    _lastElapsed = elapsed;

    _targetPixels = _targetPixels
        .clamp(_position.minScrollExtent, _position.maxScrollExtent)
        .toDouble();
    final double remaining = _targetPixels - _position.pixels;

    if (remaining.abs() <= _settleEpsilon) {
      if (remaining != 0.0) {
        _position.setPixels(_targetPixels);
      }
      _velocity = 0.0;
      _position.goIdle();
      return;
    }

    final double alpha = 1.0 - math.exp(-dt / _tauSeconds);
    final double step = remaining * alpha;
    _velocity = step / dt;
    final double overscroll = _position.setPixels(_position.pixels + step);
    if (overscroll != 0.0) {
      _velocity = 0.0;
      _position.goIdle();
    }
  }

  @override
  void applyNewDimensions() {
    if (_position.hasContentDimensions) {
      _targetPixels = _targetPixels
          .clamp(_position.minScrollExtent, _position.maxScrollExtent)
          .toDouble();
    }
  }

  @override
  bool get shouldIgnorePointer => false;

  @override
  bool get isScrolling => true;

  @override
  double get velocity => _velocity;

  @override
  void dispose() {
    _disposed = true;
    _ticker.dispose();
    super.dispose();
  }
}

/// 为无状态滚动页面自动托管 [QingyaScrollController] 生命周期。
class QingyaScrollHost extends StatefulWidget {
  const QingyaScrollHost({
    super.key,
    required this.builder,
  });

  final Widget Function(BuildContext context, ScrollController controller)
      builder;

  @override
  State<QingyaScrollHost> createState() => _QingyaScrollHostState();
}

class _QingyaScrollHostState extends State<QingyaScrollHost> {
  late final QingyaScrollController _controller = QingyaScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _controller);
}
