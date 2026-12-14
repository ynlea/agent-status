import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_growth.dart';

/// 轻芽纯矢量状态小芽渲染组件（零位图资源，覆盖 5 档每日成长形态与 5 种实时状态）。
class QingyaPlantArt extends StatelessWidget {
  const QingyaPlantArt({
    super.key,
    required this.stage,
    this.mood = SproutMood.idle,
    this.size = 48,
    this.glowStrength = 0.28,
  });

  final SproutStage stage;
  final SproutMood mood;
  final double size;
  final double glowStrength;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _VectorSproutPainter(
        stage: stage,
        mood: mood,
        glowStrength: glowStrength,
      ),
    );
  }
}

/// 纯矢量植物绘制器：绘制 5 档基础成长形态，并随离线/待确认/运行/完成切换色板与微光。
class _VectorSproutPainter extends CustomPainter {
  const _VectorSproutPainter({
    required this.stage,
    required this.mood,
    required this.glowStrength,
  });

  final SproutStage stage;
  final SproutMood mood;
  final double glowStrength;

  static const _ink = Color(0xFF4A352A);
  static const _cream = Color(0xFFFAF5EA);

  Path _leafPath(Offset base, Offset tip, double bend) {
    final mid = Offset((base.dx + tip.dx) / 2, (base.dy + tip.dy) / 2);
    final dx = tip.dx - base.dx;
    final dy = tip.dy - base.dy;
    final c1 = Offset(mid.dx - dy * bend, mid.dy + dx * bend);
    final c2 = Offset(mid.dx + dy * bend, mid.dy - dx * bend);
    return Path()
      ..moveTo(base.dx, base.dy)
      ..quadraticBezierTo(c1.dx, c1.dy, tip.dx, tip.dy)
      ..quadraticBezierTo(c2.dx, c2.dy, base.dx, base.dy)
      ..close();
  }

  void _drawLeaf(
    Canvas canvas,
    Offset base,
    Offset tip,
    double bend,
    Color bottomColor,
    Color topColor,
    double strokeW, {
    bool drawVein = true,
  }) {
    final path = _leafPath(base, tip, bend);
    final bounds = Rect.fromPoints(base, tip).inflate(strokeW * 2);
    final fill = Paint()
      ..shader = LinearGradient(
        begin: Alignment.bottomLeft,
        end: Alignment.topRight,
        colors: [bottomColor, topColor],
      ).createShader(bounds);
    canvas.drawPath(path, fill);

    final hi = Paint()
      ..color = _cream.withValues(alpha: 0.28)
      ..style = PaintingStyle.fill;
    final hiTip = Offset(
      base.dx + (tip.dx - base.dx) * 0.72,
      base.dy + (tip.dy - base.dy) * 0.72,
    );
    canvas.drawPath(_leafPath(base, hiTip, bend * 0.42), hi);

    canvas.drawPath(
      path,
      Paint()
        ..color = _ink.withValues(alpha: 0.72)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW
        ..strokeJoin = StrokeJoin.round,
    );

    if (drawVein) {
      canvas.drawLine(
        base,
        Offset(
          base.dx + (tip.dx - base.dx) * 0.68,
          base.dy + (tip.dy - base.dy) * 0.68,
        ),
        Paint()
          ..color = _cream.withValues(alpha: 0.55)
          ..strokeWidth = (strokeW * 0.65).clamp(0.6, 1.8)
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  void _drawStarBlossom(
    Canvas canvas,
    Offset center,
    double radius,
    Color petalColor,
    Color coreColor,
    double strokeW, {
    int petals = 4,
    double rotation = 0,
  }) {
    final path = Path();
    for (var i = 0; i < petals; i++) {
      final a = rotation + (i * 2 * math.pi / petals) - math.pi / 2;
      final tip = Offset(
        center.dx + math.cos(a) * radius,
        center.dy + math.sin(a) * radius,
      );
      final nextA =
          rotation + ((i + 0.5) * 2 * math.pi / petals) - math.pi / 2;
      final inner = Offset(
        center.dx + math.cos(nextA) * radius * 0.34,
        center.dy + math.sin(nextA) * radius * 0.34,
      );
      if (i == 0) {
        path.moveTo(tip.dx, tip.dy);
      } else {
        path.lineTo(tip.dx, tip.dy);
      }
      path.quadraticBezierTo(inner.dx, inner.dy, inner.dx, inner.dy);
    }
    path.close();

    canvas.drawPath(path, Paint()..color = petalColor);
    canvas.drawPath(
      path,
      Paint()
        ..color = _ink.withValues(alpha: 0.58)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW * 0.85
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.drawCircle(center, radius * 0.28, Paint()..color = coreColor);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final strokeW = (w * 0.032).clamp(0.85, 2.2);

    final offline = mood == SproutMood.offline;
    final confirm = mood == SproutMood.confirm;

    final leafBottom = offline
        ? const Color(0xFF6B7280)
        : confirm
            ? const Color(0xFFD94A5A)
            : const Color(0xFF3E7B64);
    final leafTop = offline
        ? const Color(0xFF9CA3AF)
        : confirm
            ? const Color(0xFFF698A2)
            : const Color(0xFF83B997);
    final leftLeafBottom = offline
        ? const Color(0xFF8B929E)
        : confirm
            ? const Color(0xFFF3B5BC)
            : const Color(0xFFB7C9B4);
    final leftLeafTop = offline ? const Color(0xFFD1D5DB) : _cream;
    final glowColor = confirm
        ? const Color(0xFFEF5F6B)
        : (stage == SproutStage.bloom
            ? const Color(0xFFF6D277)
            : const Color(0xFF4BB68B));

    if (glowStrength > 0.01 && !offline) {
      final glowPaint = Paint()
        ..shader = RadialGradient(
          center: const Alignment(0, -0.08),
          radius: 0.62,
          colors: [
            glowColor.withValues(
              alpha: (0.30 * glowStrength).clamp(0.0, 0.45),
            ),
            Colors.transparent,
          ],
        ).createShader(Rect.fromLTWH(0, 0, w, h));
      canvas.drawRect(Rect.fromLTWH(0, 0, w, h), glowPaint);
    }

    // 底部暖土丘弧线
    final soilPath = Path()
      ..moveTo(w * 0.27, h * 0.82)
      ..quadraticBezierTo(w * 0.50, h * 0.72, w * 0.73, h * 0.82)
      ..quadraticBezierTo(w * 0.50, h * 0.86, w * 0.27, h * 0.82)
      ..close();
    canvas.drawPath(
      soilPath,
      Paint()
        ..color = offline
            ? const Color(0xFF6B7280).withValues(alpha: 0.55)
            : const Color(0xFF9C7B63).withValues(alpha: 0.82),
    );
    canvas.drawPath(
      soilPath,
      Paint()
        ..color = _ink.withValues(alpha: 0.55)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW * 0.8,
    );

    final stemPaint = Paint()
      ..color = offline ? const Color(0xFF9CA3AF) : const Color(0xFF5D6B52)
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.056).clamp(1.3, 3.4)
      ..strokeCap = StrokeCap.round;

    switch (stage) {
      case SproutStage.seed:
        _drawLeaf(
          canvas,
          Offset(w * 0.45, h * 0.79),
          Offset(w * 0.56, h * 0.44),
          0.46,
          offline ? const Color(0xFF7B808C) : const Color(0xFFA07352),
          offline ? const Color(0xFFD1D5DB) : const Color(0xFFF3DEC6),
          strokeW,
          drawVein: false,
        );
        canvas.drawCircle(
          Offset(w * 0.57, h * 0.41),
          (w * 0.055).clamp(1.4, 3.5),
          Paint()..color = leafTop,
        );
        break;

      case SproutStage.germinate:
        final stem = Path()
          ..moveTo(w * 0.48, h * 0.79)
          ..quadraticBezierTo(w * 0.46, h * 0.62, w * 0.51, h * 0.52);
        canvas.drawPath(stem, stemPaint);
        _drawLeaf(
          canvas,
          Offset(w * 0.51, h * 0.54),
          Offset(w * 0.75, h * 0.30),
          0.34,
          leafBottom,
          leafTop,
          strokeW,
        );
        canvas.drawCircle(
          Offset(w * 0.41, h * 0.56),
          (w * 0.052).clamp(1.2, 3.2),
          Paint()..color = _cream,
        );
        break;

      case SproutStage.sprout:
        canvas.drawLine(
          Offset(w * 0.49, h * 0.56),
          Offset(w * 0.49, h * 0.79),
          stemPaint,
        );
        _drawLeaf(
          canvas,
          Offset(w * 0.48, h * 0.60),
          Offset(w * 0.21, h * 0.36),
          0.33,
          leftLeafBottom,
          leftLeafTop,
          strokeW,
        );
        _drawLeaf(
          canvas,
          Offset(w * 0.51, h * 0.56),
          Offset(w * 0.79, h * 0.26),
          0.34,
          leafBottom,
          leafTop,
          strokeW,
        );
        break;

      case SproutStage.flourish:
        canvas.drawLine(
          Offset(w * 0.50, h * 0.44),
          Offset(w * 0.50, h * 0.79),
          stemPaint,
        );
        _drawLeaf(
          canvas,
          Offset(w * 0.49, h * 0.64),
          Offset(w * 0.20, h * 0.44),
          0.32,
          leftLeafBottom,
          leftLeafTop,
          strokeW,
        );
        _drawLeaf(
          canvas,
          Offset(w * 0.51, h * 0.60),
          Offset(w * 0.81, h * 0.39),
          0.32,
          leafBottom,
          leafTop,
          strokeW,
        );
        _drawLeaf(
          canvas,
          Offset(w * 0.50, h * 0.47),
          Offset(w * 0.64, h * 0.18),
          0.32,
          leafBottom,
          leafTop,
          strokeW,
        );
        canvas.drawCircle(
          Offset(w * 0.67, h * 0.34),
          (w * 0.038).clamp(1.1, 2.5),
          Paint()..color = _cream.withValues(alpha: 0.92),
        );
        break;

      case SproutStage.bloom:
        canvas.drawLine(
          Offset(w * 0.50, h * 0.40),
          Offset(w * 0.50, h * 0.79),
          stemPaint,
        );
        _drawLeaf(
          canvas,
          Offset(w * 0.49, h * 0.65),
          Offset(w * 0.19, h * 0.46),
          0.32,
          leftLeafBottom,
          leftLeafTop,
          strokeW,
        );
        _drawLeaf(
          canvas,
          Offset(w * 0.51, h * 0.62),
          Offset(w * 0.81, h * 0.43),
          0.32,
          leafBottom,
          leafTop,
          strokeW,
        );
        _drawLeaf(
          canvas,
          Offset(w * 0.49, h * 0.50),
          Offset(w * 0.28, h * 0.28),
          0.30,
          leafBottom,
          leafTop,
          strokeW,
        );
        _drawStarBlossom(
          canvas,
          Offset(w * 0.54, h * 0.27),
          w * 0.155,
          offline
              ? const Color(0xFFD1D5DB)
              : confirm
                  ? const Color(0xFFFDA4AF)
                  : const Color(0xFFFDE68A),
          Colors.white,
          strokeW,
          petals: 4,
        );
        break;
    }
  }

  @override
  bool shouldRepaint(covariant _VectorSproutPainter oldDelegate) {
    return oldDelegate.stage != stage ||
        oldDelegate.mood != mood ||
        (oldDelegate.glowStrength - glowStrength).abs() > 0.01;
  }
}
