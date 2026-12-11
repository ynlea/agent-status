import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

/// 全局深浅主题圆形揭露过渡控制器：
/// 由 [QingyaThemeRevealHost] 托管，在切换深浅主题时负责截取旧画面快照，
/// 再以点击位置为圆心向外扩散揭开新主题。
class QingyaThemeRevealController {
  _QingyaThemeRevealHostState? _state;

  /// 当前是否正在播放主题切换圆形揭露动画。
  bool get isAnimating => _state?._isRevealing ?? false;

  void _attach(_QingyaThemeRevealHostState state) {
    _state = state;
  }

  void _detach(_QingyaThemeRevealHostState state) {
    if (_state == state) {
      _state = null;
    }
  }

  /// 触发一次圆形揭露主题切换：
  /// - [origin] 为全局坐标系中的扩散圆心（通常为按钮中心）；为空时默认取窗口中心。
  /// - [reducedMotion] 为 true 时跳过截屏与扩散动画，直接提交主题切换。
  /// - [onSwitchTheme] 同步提交目标主题状态。
  void trigger({
    required VoidCallback onSwitchTheme,
    Offset? origin,
    bool reducedMotion = false,
  }) {
    final host = _state;
    if (host == null) {
      onSwitchTheme();
      return;
    }
    host._trigger(
      onSwitchTheme: onSwitchTheme,
      origin: origin,
      reducedMotion: reducedMotion,
    );
  }
}

/// 全屏主题圆形揭露宿主（类似 View Transitions / Telegram 涟漪切换）：
/// - 正常状态下零额外裁剪层，仅保留稳定绘制边界
/// - 切换时在光栅线程将旧画面烘焙为独立 GPU 纹理作为顶层快照，底层在隔离边界内切好新主题
/// - 等新主题首帧构建与图层缓存完成后再启动 0 -> 1 扩散计时，彻底避免主题重建耗时吞掉动画帧
/// - 连续快速点击可无缝承接当前画面再次扩散，动画结束后延迟至下一帧安全释放 GPU 纹理
class QingyaThemeRevealHost extends StatefulWidget {
  const QingyaThemeRevealHost({
    super.key,
    required this.controller,
    required this.builder,
    this.onRevealingChanged,
    this.duration = defaultDuration,
    this.curve = defaultCurve,
    this.useSyncCapture,
  });

  static const Duration defaultDuration = Duration(milliseconds: 520);
  static const Curve defaultCurve = Curves.fastOutSlowIn;

  final QingyaThemeRevealController controller;
  final Widget Function(BuildContext context, bool isRevealing) builder;
  final ValueChanged<bool>? onRevealingChanged;
  final Duration duration;
  final Curve curve;

  /// 仅用于测试或显式指定抓帧模式；默认真机走异步 GPU 纹理 `toImage`，自动化测试走 `toImageSync`。
  final bool? useSyncCapture;

  @override
  State<QingyaThemeRevealHost> createState() => _QingyaThemeRevealHostState();
}

class _QingyaThemeRevealHostState extends State<QingyaThemeRevealHost>
    with SingleTickerProviderStateMixin {
  final GlobalKey _boundaryKey = GlobalKey();
  late final AnimationController _animController;
  late CurvedAnimation _curvedAnimation;

  ui.Image? _snapshot;
  final Set<ui.Image> _pendingDisposals = <ui.Image>{};
  Offset _origin = Offset.zero;
  bool _isRevealing = false;
  int _requestSeq = 0;

  bool get _shouldUseSyncCapture =>
      widget.useSyncCapture ??
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: widget.duration,
    )..addStatusListener(_handleAnimationStatus);
    _curvedAnimation = CurvedAnimation(
      parent: _animController,
      curve: widget.curve,
    );
    widget.controller._attach(this);
  }

  @override
  void didUpdateWidget(covariant QingyaThemeRevealHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller._detach(this);
      widget.controller._attach(this);
    }
    if (oldWidget.duration != widget.duration) {
      _animController.duration = widget.duration;
    }
    if (oldWidget.curve != widget.curve) {
      _curvedAnimation.dispose();
      _curvedAnimation = CurvedAnimation(
        parent: _animController,
        curve: widget.curve,
      );
    }
  }

  @override
  void dispose() {
    widget.controller._detach(this);
    _requestSeq++;
    if (_isRevealing) {
      _isRevealing = false;
      widget.onRevealingChanged?.call(false);
    }
    _animController.removeStatusListener(_handleAnimationStatus);
    _curvedAnimation.dispose();
    _animController.dispose();
    _snapshot?.dispose();
    _snapshot = null;
    for (final img in _pendingDisposals) {
      img.dispose();
    }
    _pendingDisposals.clear();
    super.dispose();
  }

  void _handleAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _clearRevealState();
    }
  }

  void _scheduleImageDisposal(ui.Image image) {
    _pendingDisposals.add(image);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_pendingDisposals.remove(image)) {
        image.dispose();
      }
    });
  }

  void _clearRevealState() {
    final prev = _snapshot;
    final wasRevealing = _isRevealing;
    if (prev == null && !wasRevealing) return;
    if (mounted) {
      setState(() {
        _snapshot = null;
        _isRevealing = false;
      });
    } else {
      _snapshot = null;
      _isRevealing = false;
    }
    if (wasRevealing) {
      widget.onRevealingChanged?.call(false);
    }
    if (prev != null) {
      _scheduleImageDisposal(prev);
    }
  }

  void _cancelAndClear() {
    _requestSeq++;
    _animController.stop();
    _clearRevealState();
  }

  bool _debugNeedsPaint(RenderRepaintBoundary boundary) {
    var needsPaint = false;
    assert(() {
      needsPaint = boundary.debugNeedsPaint;
      return true;
    }());
    return needsPaint;
  }

  void _trigger({
    required VoidCallback onSwitchTheme,
    Offset? origin,
    bool reducedMotion = false,
  }) {
    if (!mounted || reducedMotion || widget.duration <= Duration.zero) {
      _cancelAndClear();
      onSwitchTheme();
      return;
    }

    final boundary = _boundaryKey.currentContext?.findRenderObject()
        as RenderRepaintBoundary?;
    if (boundary == null ||
        !boundary.attached ||
        !boundary.hasSize ||
        boundary.size.isEmpty) {
      _cancelAndClear();
      onSwitchTheme();
      return;
    }

    final seq = ++_requestSeq;
    if (!_debugNeedsPaint(boundary)) {
      unawaited(
        _captureAndStart(
          seq: seq,
          boundary: boundary,
          origin: origin,
          onSwitchTheme: onSwitchTheme,
        ),
      );
      return;
    }

    // 若本帧已有待绘制更新（如按钮按下水波纹或页面持续动效），等本帧绘制完成后立刻抓帧并切换主题。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || seq != _requestSeq) return;
      final latest = _boundaryKey.currentContext?.findRenderObject()
          as RenderRepaintBoundary?;
      if (latest == null ||
          !latest.attached ||
          !latest.hasSize ||
          latest.size.isEmpty ||
          _debugNeedsPaint(latest)) {
        _cancelAndClear();
        onSwitchTheme();
        return;
      }
      unawaited(
        _captureAndStart(
          seq: seq,
          boundary: latest,
          origin: origin,
          onSwitchTheme: onSwitchTheme,
        ),
      );
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  Future<void> _captureAndStart({
    required int seq,
    required RenderRepaintBoundary boundary,
    required Offset? origin,
    required VoidCallback onSwitchTheme,
  }) async {
    final dpr = (View.maybeOf(context)?.devicePixelRatio ??
            MediaQuery.maybeDevicePixelRatioOf(context) ??
            1.0)
        .clamp(1.0, 1.5);
    final size = boundary.size;
    final localOrigin = origin != null
        ? _clampToSize(boundary.globalToLocal(origin), size)
        : size.center(Offset.zero);

    ui.Image captured;
    try {
      if (_shouldUseSyncCapture) {
        captured = boundary.toImageSync(pixelRatio: dpr);
      } else {
        // 真机在光栅线程异步烘焙独立 GPU 纹理，避免 Skia/Impeller 延迟重放整页 DisplayList 卡顿。
        captured = await boundary.toImage(pixelRatio: dpr);
      }
    } catch (_) {
      if (!mounted || seq != _requestSeq) return;
      _cancelAndClear();
      onSwitchTheme();
      return;
    }

    if (!mounted || seq != _requestSeq) {
      captured.dispose();
      return;
    }

    final prev = _snapshot;
    final wasRevealing = _isRevealing;
    _animController.stop();
    // 先将进度固定在 0.0，确保新主题重建期间顶层旧快照 100% 完整遮挡，零闪烁。
    _animController.value = 0.0;
    setState(() {
      _snapshot = captured;
      _origin = localOrigin;
      _isRevealing = true;
    });
    if (!wasRevealing) {
      widget.onRevealingChanged?.call(true);
    }
    if (prev != null) {
      _scheduleImageDisposal(prev);
    }

    // 在旧画面快照已覆盖且主题过渡时长已归零后同步提交新主题。
    onSwitchTheme();

    // 关键：等新主题首帧真正完成构建、布局并缓存到独立 RepaintBoundary 图层后再起播扩散计时器，
    // 防止新主题首帧重建耗时直接吞掉整个动画时长。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || seq != _requestSeq || _snapshot == null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || seq != _requestSeq || _snapshot == null) return;
        unawaited(_animController.forward(from: 0.0));
      });
      SchedulerBinding.instance.scheduleFrame();
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  Offset _clampToSize(Offset point, Size size) {
    return Offset(
      point.dx.clamp(0.0, size.width),
      point.dy.clamp(0.0, size.height),
    );
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    return RepaintBoundary(
      key: _boundaryKey,
      child: Stack(
        alignment: Alignment.topLeft,
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: widget.builder(context, _isRevealing),
          ),
          if (snapshot != null)
            Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: CustomPaint(
                    key: const ValueKey('qingya-theme-reveal-overlay'),
                    painter: _CircularRevealOverlayPainter(
                      snapshot: snapshot,
                      origin: _origin,
                      progress: _curvedAnimation,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CircularRevealOverlayPainter extends CustomPainter {
  _CircularRevealOverlayPainter({
    required this.snapshot,
    required this.origin,
    required this.progress,
  }) : super(repaint: progress);

  final ui.Image snapshot;
  final Offset origin;
  final Animation<double> progress;

  static final Paint _imagePaint = Paint()..filterQuality = FilterQuality.low;

  /// 计算从 [origin] 覆盖整个矩形 [size] 所需的最小半径（含 1px 抗锯齿余量）。
  static double maxRadiusFor(Size size, Offset origin) {
    final dx = math.max(origin.dx.abs(), (size.width - origin.dx).abs());
    final dy = math.max(origin.dy.abs(), (size.height - origin.dy).abs());
    return math.sqrt(dx * dx + dy * dy) + 1.0;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final t = progress.value.clamp(0.0, 1.0);
    if (t >= 1.0) return;

    final rect = Offset.zero & size;
    final src = Rect.fromLTWH(
      0,
      0,
      snapshot.width.toDouble(),
      snapshot.height.toDouble(),
    );
    if (t <= 0.0) {
      canvas.drawImageRect(snapshot, src, rect, _imagePaint);
      return;
    }

    final radius = maxRadiusFor(size, origin) * t;
    final holePath = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(rect)
      ..addOval(Rect.fromCircle(center: origin, radius: radius));

    canvas.save();
    canvas.clipPath(holePath, doAntiAlias: true);
    canvas.drawImageRect(snapshot, src, rect, _imagePaint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _CircularRevealOverlayPainter oldDelegate) {
    return oldDelegate.snapshot != snapshot ||
        oldDelegate.origin != origin ||
        oldDelegate.progress != progress;
  }
}
