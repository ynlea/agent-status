import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_growth.dart';

/// 轻芽灵动岛动态生长嫩芽徽标：
/// - 5 档每日成长形态：休眠种 → 破土芽 → 初生嫩芽 → 抽枝展叶 → 繁芽初绽
/// - 5 种实时情绪响应：离线灰阶、空闲静置、运行舒展发光、待确认轻晃变色、完成亮起
/// - 空闲与离线态不启动动画循环，保持零额外开销；遵循系统减弱动态效果设置。
class QingyaSproutBadge extends StatefulWidget {
  const QingyaSproutBadge({
    super.key,
    required this.growth,
    this.size = 24,
    this.dotColor,
    this.showBackdrop = true,
    this.animate = true,
  });

  final SproutGrowthState growth;
  final double size;

  /// 右下角连接状态小圆点颜色（传 null 时不绘制状态角点）。
  final Color? dotColor;

  /// 是否显示深邃黑曜石圆形底托（灵动岛顶栏/胶囊使用 true，独立展示可使用 false）。
  final bool showBackdrop;

  /// 允许测试或低功耗场景关闭循环动画。
  final bool animate;

  @override
  State<QingyaSproutBadge> createState() => _QingyaSproutBadgeState();
}

class _QingyaSproutBadgeState extends State<QingyaSproutBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  bool get _wantsMotion =>
      widget.animate && widget.growth.mood.shouldAnimate;

  Duration get _periodForMood => switch (widget.growth.mood) {
        SproutMood.confirm => const Duration(milliseconds: 1700),
        SproutMood.working => const Duration(milliseconds: 2600),
        _ => const Duration(milliseconds: 2200),
      };

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: _periodForMood);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant QingyaSproutBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.growth.mood != widget.growth.mood ||
        oldWidget.animate != widget.animate) {
      _ctrl.duration = _periodForMood;
      _syncAnimation();
    }
  }

  void _syncAnimation() {
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    if (_wantsMotion && !disableAnim) {
      if (!_ctrl.isAnimating) {
        _ctrl.repeat();
      }
    } else {
      if (_ctrl.isAnimating) {
        _ctrl.stop();
      }
      _ctrl.value = 0;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mood = widget.growth.mood;
    final stage = widget.growth.stage;

    final borderAccent = switch (mood) {
      SproutMood.confirm => const Color(0xFFEF5F6B),
      SproutMood.working => const Color(0xFF34D399),
      SproutMood.done => const Color(0xFF22BE8A),
      SproutMood.idle => stage == SproutStage.bloom
          ? const Color(0xFFFDE68A).withValues(alpha: 0.48)
          : Colors.white.withValues(alpha: 0.16),
      SproutMood.offline => Colors.white.withValues(alpha: 0.12),
    };

    final glyph = AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        final phase = _ctrl.value;
        double tilt = 0;
        double glow = 0.28;
        double scale = 1.0;

        if (mood == SproutMood.working) {
          final wave = math.sin(phase * 2 * math.pi);
          tilt = wave * 0.075;
          glow = 0.45 + 0.35 * (0.5 + 0.5 * math.cos(phase * 2 * math.pi));
          scale = 1.0 + 0.025 * (0.5 + 0.5 * wave);
        } else if (mood == SproutMood.confirm) {
          // 前 45% 周期做两次轻快摇晃，后半段短停，提醒醒目又不杂乱。
          if (phase < 0.45) {
            final local = phase / 0.45;
            final env = math.sin(local * math.pi);
            tilt = math.sin(local * 4 * math.pi) * 0.16 * env;
            scale = 1.0 + 0.045 * env;
          }
          glow = 0.55 + 0.40 * (0.5 + 0.5 * math.sin(phase * 2 * math.pi));
        } else if (mood == SproutMood.done) {
          glow = 0.65;
        } else if (mood == SproutMood.offline) {
          glow = 0.0;
        }

        return Transform.scale(
          scale: scale,
          child: Transform.rotate(
            angle: tilt,
            alignment: const Alignment(0, 0.55),
            child: CustomPaint(
              size: Size.square(widget.size),
              painter: _QingyaSproutPainter(
                stage: stage,
                mood: mood,
                glowStrength: glow,
              ),
            ),
          ),
        );
      },
    );

    final body = widget.showBackdrop
        ? Container(
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF1F222A), Color(0xFF101217)],
              ),
              border: Border.all(
                color: borderAccent.withValues(
                  alpha: mood == SproutMood.confirm ? 0.72 : 0.42,
                ),
                width: mood == SproutMood.confirm ? 1.1 : 0.85,
              ),
              boxShadow: (mood == SproutMood.confirm ||
                      mood == SproutMood.working ||
                      stage == SproutStage.bloom)
                  ? [
                      BoxShadow(
                        color: borderAccent.withValues(
                          alpha: mood == SproutMood.confirm ? 0.32 : 0.22,
                        ),
                        blurRadius: 7,
                        spreadRadius: 0.2,
                      ),
                    ]
                  : null,
            ),
            clipBehavior: Clip.antiAlias,
            child: glyph,
          )
        : SizedBox.square(dimension: widget.size, child: glyph);

    if (widget.dotColor == null) return body;

    final dotSize = (widget.size * 0.28).clamp(6.0, 9.0);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        body,
        Positioned(
          right: -1,
          bottom: -1,
          child: Container(
            width: dotSize,
            height: dotSize,
            decoration: BoxDecoration(
              color: widget.dotColor,
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0xF50B0C0F), width: 1.4),
            ),
          ),
        ),
      ],
    );
  }
}

class _QingyaSproutPainter extends CustomPainter {
  const _QingyaSproutPainter({
    required this.stage,
    required this.mood,
    required this.glowStrength,
  });

  final SproutStage stage;
  final SproutMood mood;
  final double glowStrength;

  Path _vesicaLeaf(Offset base, Offset tip, double bend) {
    final mid = Offset((base.dx + tip.dx) / 2, (base.dy + tip.dy) / 2);
    final dx = tip.dx - base.dx;
    final dy = tip.dy - base.dy;
    final nx = -dy;
    final ny = dx;
    final c1 = Offset(mid.dx + nx * bend, mid.dy + ny * bend);
    final c2 = Offset(mid.dx - nx * bend, mid.dy - ny * bend);
    return Path()
      ..moveTo(base.dx, base.dy)
      ..quadraticBezierTo(c1.dx, c1.dy, tip.dx, tip.dy)
      ..quadraticBezierTo(c2.dx, c2.dy, base.dx, base.dy)
      ..close();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final bool offline = mood == SproutMood.offline;
    final bool confirm = mood == SproutMood.confirm;

    final Color ivory = offline
        ? const Color(0xFF9CA3AF)
        : confirm
            ? const Color(0xFFFFE4E6)
            : const Color(0xFFF4F4F6);

    final Color leafTop = offline
        ? const Color(0xFF8B929E)
        : confirm
            ? const Color(0xFFFF8590)
            : mood == SproutMood.done
                ? const Color(0xFF6EE7B7)
                : const Color(0xFF4AE4A2);

    final Color leafBottom = offline
        ? const Color(0xFF5A606D)
        : confirm
            ? const Color(0xFFE11D48)
            : const Color(0xFF0EA672);

    final Color glowColor = confirm
        ? const Color(0xFFEF5F6B)
        : stage == SproutStage.bloom
            ? const Color(0xFFFDE68A)
            : const Color(0xFF22D399);

    if (glowStrength > 0.01) {
      final glowPaint = Paint()
        ..shader = RadialGradient(
          center: const Alignment(0.08, -0.10),
          radius: 0.65,
          colors: [
            glowColor.withValues(alpha: (0.28 * glowStrength).clamp(0.0, 0.42)),
            Colors.transparent,
          ],
        ).createShader(Rect.fromLTWH(0, 0, w, h));
      canvas.drawRect(Rect.fromLTWH(0, 0, w, h), glowPaint);
    }

    // 底部柔和土壤弧线（统一锚定视觉重心）
    final soilPaint = Paint()
      ..color = Colors.white.withValues(alpha: offline ? 0.14 : 0.24)
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.055).clamp(1.0, 2.6)
      ..strokeCap = StrokeCap.round;
    final soilPath = Path()
      ..moveTo(w * 0.30, h * 0.80)
      ..quadraticBezierTo(w * 0.50, h * 0.74, w * 0.70, h * 0.80);
    canvas.drawPath(soilPath, soilPaint);

    Paint leafGradientPaint(Offset a, Offset b) => Paint()
      ..shader = LinearGradient(
        begin: Alignment.bottomLeft,
        end: Alignment.topRight,
        colors: [leafBottom, leafTop],
      ).createShader(Rect.fromPoints(a, b))
      ..style = PaintingStyle.fill;

    final stemPaint = Paint()
      ..color = ivory
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.068).clamp(1.4, 3.6)
      ..strokeCap = StrokeCap.round;

    switch (stage) {
      case SproutStage.seed:
        // 饱满几何种子 + 顶部一点即将萌发的新绿微光
        final seedPath = _vesicaLeaf(
          Offset(w * 0.46, h * 0.76),
          Offset(w * 0.55, h * 0.44),
          0.44,
        );
        canvas.drawPath(
          seedPath,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: [
                ivory.withValues(alpha: 0.75),
                leafTop,
              ],
            ).createShader(Rect.fromLTWH(w * 0.35, h * 0.42, w * 0.32, h * 0.36)),
        );
        // 种子微缝高光
        canvas.drawCircle(
          Offset(w * 0.56, h * 0.41),
          (w * 0.055).clamp(1.2, 2.8),
          Paint()..color = leafTop.withValues(alpha: offline ? 0.4 : 0.9),
        );
        break;

      case SproutStage.germinate:
        // 弧形细茎 + 单片舒展新叶
        final stem = Path()
          ..moveTo(w * 0.48, h * 0.78)
          ..quadraticBezierTo(w * 0.47, h * 0.62, w * 0.51, h * 0.52);
        canvas.drawPath(stem, stemPaint);
        final shootBase = Offset(w * 0.51, h * 0.54);
        final shootTip = Offset(w * 0.74, h * 0.30);
        canvas.drawPath(
          _vesicaLeaf(shootBase, shootTip, 0.34),
          leafGradientPaint(shootBase, shootTip),
        );
        // 左侧微小萌芽苞点
        canvas.drawCircle(
          Offset(w * 0.41, h * 0.56),
          (w * 0.05).clamp(1.1, 2.6),
          Paint()..color = ivory.withValues(alpha: 0.85),
        );
        break;

      case SproutStage.sprout:
        // 经典轻芽双叶（左纸白 + 右翠绿主芽）
        canvas.drawLine(
          Offset(w * 0.48, h * 0.58),
          Offset(w * 0.48, h * 0.78),
          stemPaint,
        );
        final leftLeaf = _vesicaLeaf(
          Offset(w * 0.48, h * 0.60),
          Offset(w * 0.22, h * 0.36),
          0.32,
        );
        canvas.drawPath(leftLeaf, Paint()..color = ivory);

        final rightBase = Offset(w * 0.52, h * 0.55);
        final rightTip = Offset(w * 0.78, h * 0.25);
        canvas.drawPath(
          _vesicaLeaf(rightBase, rightTip, 0.34),
          leafGradientPaint(rightBase, rightTip),
        );
        break;

      case SproutStage.flourish:
        // 抽枝展叶：修长主茎 + 双侧叶 + 顶部舒展新嫩芽
        canvas.drawLine(
          Offset(w * 0.50, h * 0.44),
          Offset(w * 0.50, h * 0.78),
          stemPaint,
        );
        canvas.drawPath(
          _vesicaLeaf(
            Offset(w * 0.49, h * 0.63),
            Offset(w * 0.21, h * 0.44),
            0.31,
          ),
          Paint()..color = ivory,
        );
        final rBase = Offset(w * 0.51, h * 0.60);
        final rTip = Offset(w * 0.80, h * 0.39);
        canvas.drawPath(
          _vesicaLeaf(rBase, rTip, 0.31),
          leafGradientPaint(rBase, rTip),
        );
        final topBase = Offset(w * 0.50, h * 0.48);
        final topTip = Offset(w * 0.63, h * 0.18);
        canvas.drawPath(
          _vesicaLeaf(topBase, topTip, 0.32),
          leafGradientPaint(topBase, topTip),
        );
        break;

      case SproutStage.bloom:
        // 繁芽初绽：舒展三叶 + 顶部暖金初绽星花
        canvas.drawLine(
          Offset(w * 0.50, h * 0.42),
          Offset(w * 0.50, h * 0.78),
          stemPaint,
        );
        canvas.drawPath(
          _vesicaLeaf(
            Offset(w * 0.49, h * 0.64),
            Offset(w * 0.20, h * 0.45),
            0.31,
          ),
          Paint()..color = ivory,
        );
        final rBase = Offset(w * 0.51, h * 0.62);
        final rTip = Offset(w * 0.80, h * 0.42);
        canvas.drawPath(
          _vesicaLeaf(rBase, rTip, 0.31),
          leafGradientPaint(rBase, rTip),
        );
        final midBase = Offset(w * 0.49, h * 0.50);
        final midTip = Offset(w * 0.30, h * 0.27);
        canvas.drawPath(
          _vesicaLeaf(midBase, midTip, 0.30),
          leafGradientPaint(midBase, midTip),
        );
        // 顶部柔和四角星苞（暖金象牙）
        final blossomCenter = Offset(w * 0.54, h * 0.27);
        final br = w * 0.145;
        final blossom = Path()
          ..moveTo(blossomCenter.dx, blossomCenter.dy - br)
          ..quadraticBezierTo(
            blossomCenter.dx + br * 0.26,
            blossomCenter.dy - br * 0.26,
            blossomCenter.dx + br,
            blossomCenter.dy,
          )
          ..quadraticBezierTo(
            blossomCenter.dx + br * 0.26,
            blossomCenter.dy + br * 0.26,
            blossomCenter.dx,
            blossomCenter.dy + br,
          )
          ..quadraticBezierTo(
            blossomCenter.dx - br * 0.26,
            blossomCenter.dy + br * 0.26,
            blossomCenter.dx - br,
            blossomCenter.dy,
          )
          ..quadraticBezierTo(
            blossomCenter.dx - br * 0.26,
            blossomCenter.dy - br * 0.26,
            blossomCenter.dx,
            blossomCenter.dy - br,
          )
          ..close();
        final Color blossomColor = offline
            ? const Color(0xFFD1D5DB)
            : confirm
                ? const Color(0xFFFDA4AF)
                : const Color(0xFFFDE68A);
        canvas.drawPath(blossom, Paint()..color = blossomColor);
        canvas.drawCircle(
          blossomCenter,
          (w * 0.042).clamp(1.0, 2.4),
          Paint()..color = Colors.white,
        );
        break;
    }
  }

  @override
  bool shouldRepaint(covariant _QingyaSproutPainter oldDelegate) {
    return oldDelegate.stage != stage ||
        oldDelegate.mood != mood ||
        (oldDelegate.glowStrength - glowStrength).abs() > 0.01;
  }
}
