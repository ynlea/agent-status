import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../theme/qingya_theme.dart';

/// 极简几何嫩芽品牌标（与全平台应用图标统一，适配现代石墨纸白主题与灵动岛）。
class QingyaBrandMark extends StatelessWidget {
  const QingyaBrandMark({
    super.key,
    this.size = 28,
    this.monochrome = false,
  });

  final double size;
  final bool monochrome;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    const bgTop = Color(0xFF232327);
    const bgBottom = Color(0xFF111113);

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [bgTop, bgBottom],
        ),
        borderRadius: BorderRadius.circular(size * 0.24),
        border: Border.all(
          color: Colors.white.withValues(alpha: c.isDark ? 0.14 : 0.09),
          width: 0.8,
        ),
        boxShadow: [
          BoxShadow(
            color: c.shadow,
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: CustomPaint(
        painter: _BrandGlyphPainter(
          ivoryColor: const Color(0xFFF4F4F6),
          sproutTop: monochrome
              ? const Color(0xFFD4D4D8)
              : const Color(0xFF4AE4A2),
          sproutBottom: monochrome
              ? const Color(0xFFA1A1AA)
              : const Color(0xFF0EA672),
          showGlow: !monochrome,
        ),
      ),
    );
  }
}

class _BrandGlyphPainter extends CustomPainter {
  const _BrandGlyphPainter({
    required this.ivoryColor,
    required this.sproutTop,
    required this.sproutBottom,
    required this.showGlow,
  });

  final Color ivoryColor;
  final Color sproutTop;
  final Color sproutBottom;
  final bool showGlow;

  Path _vesicaLeafPath(
    Offset base,
    Offset tip,
    double bend,
  ) {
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

    if (showGlow) {
      final glowPaint = Paint()
        ..shader = RadialGradient(
          center: const Alignment(0.18, -0.12),
          radius: 0.62,
          colors: [
            const Color(0xFF22D399).withValues(alpha: 0.18),
            Colors.transparent,
          ],
        ).createShader(Rect.fromLTWH(0, 0, w, h));
      canvas.drawRect(Rect.fromLTWH(0, 0, w, h), glowPaint);
    }

    // 左侧纸白嫩叶 + 顺滑圆头茎干
    final stemPaint = Paint()
      ..color = ivoryColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.068).clamp(1.6, 5.2)
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(w * 0.476, h * 0.598),
      Offset(w * 0.476, h * 0.778),
      stemPaint,
    );

    final leftLeaf = _vesicaLeafPath(
      Offset(w * 0.476, h * 0.612),
      Offset(w * 0.218, h * 0.368),
      0.32,
    );
    canvas.drawPath(
      leftLeaf,
      Paint()
        ..color = ivoryColor
        ..style = PaintingStyle.fill,
    );

    // 右侧翠绿主芽（微离缝，向上延展）
    final rightBase = Offset(w * 0.528, h * 0.556);
    final rightTip = Offset(w * 0.782, h * 0.236);
    final rightLeaf = _vesicaLeafPath(rightBase, rightTip, 0.34);
    final rightPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.bottomLeft,
        end: Alignment.topRight,
        colors: [sproutBottom, sproutTop],
      ).createShader(Rect.fromPoints(rightBase, rightTip))
      ..style = PaintingStyle.fill;
    canvas.drawPath(rightLeaf, rightPaint);
  }

  @override
  bool shouldRepaint(covariant _BrandGlyphPainter oldDelegate) {
    return oldDelegate.ivoryColor != ivoryColor ||
        oldDelegate.sproutTop != sproutTop ||
        oldDelegate.sproutBottom != sproutBottom ||
        oldDelegate.showGlow != showGlow;
  }
}

/// 键盘快捷键键帽（仅用于桌面端快捷键提示）。
class KbdChip extends StatelessWidget {
  const KbdChip({
    super.key,
    required this.label,
  });

  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2.5),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.xs),
        border: Border.all(color: c.hairline),
      ),
      child: Text(
        label,
        style: qingyaMonoStyle(
          size: 10,
          weight: FontWeight.w500,
          color: c.textTertiary,
          height: 1.1,
        ),
      ),
    );
  }
}

/// 可复制的柔和等宽命令片段框（用于设备配对命令展示）。
class CodeSnippetBox extends StatelessWidget {
  const CodeSnippetBox({
    super.key,
    required this.code,
    this.caption,
    this.copySuccessMessage = '已复制到剪贴板',
  });

  final String code;
  final String? caption;
  final String copySuccessMessage;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(color: c.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (caption != null && caption!.isNotEmpty) ...[
            Text(
              caption!,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: c.textTertiary,
              ),
            ),
            const SizedBox(height: 6),
          ],
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SelectableText(
                  code,
                  style: qingyaMonoStyle(
                    size: 12,
                    color: c.textPrimary,
                    height: 1.5,
                    tabular: false,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: '复制命令',
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: code));
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(copySuccessMessage)),
                    );
                  }
                },
                icon: Icon(
                  Icons.copy_rounded,
                  size: 16,
                  color: c.textSecondary,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
