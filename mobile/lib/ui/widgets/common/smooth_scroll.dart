import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// 跨端统一滚动物理：
/// - 触屏与 macOS 保持丝滑的弹性惯性（iOS 级减速率）
/// - Windows / Linux 桌面走原生直出，滚轮一格一步即时响应，零缓动滞后拖尾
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

/// 跨端滚动控制器：桌面鼠标滚轮走 Flutter 原生直出，保证即滚即达、不拖尾。
class QingyaScrollController extends ScrollController {
  QingyaScrollController({
    super.initialScrollOffset,
    super.keepScrollOffset,
    super.debugLabel,
  });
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
