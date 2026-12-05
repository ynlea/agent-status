import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../theme/qingya_theme.dart';

/// 极简几何矢量品牌标（替代旧版猫咪插画，适配冷灰极客控制台与灵动岛）。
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
    final bg = monochrome
        ? (c.isDark ? const Color(0xFF1A1D26) : const Color(0xFF111318))
        : c.primary;
    final borderColor = monochrome
        ? c.border
        : c.primary.withValues(alpha: c.isDark ? 0.55 : 0.25);

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(size * 0.26),
        border: Border.all(color: borderColor, width: 1),
      ),
      child: CustomPaint(
        painter: _BrandGlyphPainter(
          strokeColor: Colors.white,
          pulseColor: monochrome ? c.primary : const Color(0xFFA5F3FC),
        ),
      ),
    );
  }
}

class _BrandGlyphPainter extends CustomPainter {
  const _BrandGlyphPainter({
    required this.strokeColor,
    required this.pulseColor,
  });

  final Color strokeColor;
  final Color pulseColor;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stroke = Paint()
      ..color = strokeColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.09).clamp(1.4, 3.0)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // 终端提示符尖角 `>`
    final chevron = Path()
      ..moveTo(w * 0.27, h * 0.34)
      ..lineTo(w * 0.48, h * 0.50)
      ..lineTo(w * 0.27, h * 0.66);
    canvas.drawPath(chevron, stroke);

    // 底部基线 `_`
    canvas.drawLine(
      Offset(w * 0.53, h * 0.66),
      Offset(w * 0.72, h * 0.66),
      stroke,
    );

    // 右上角实时遥测圆点
    final dot = Paint()
      ..color = pulseColor
      ..style = PaintingStyle.fill;
    canvas.drawCircle(
      Offset(w * 0.70, h * 0.33),
      (w * 0.085).clamp(1.8, 3.6),
      dot,
    );
  }

  @override
  bool shouldRepaint(covariant _BrandGlyphPainter oldDelegate) {
    return oldDelegate.strokeColor != strokeColor ||
        oldDelegate.pulseColor != pulseColor;
  }
}

/// 键盘快捷键键帽（如 Ctrl K / Esc）。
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
      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: c.border),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontFamily: 'monospace',
          fontWeight: FontWeight.w600,
          color: c.textTertiary,
          height: 1.1,
        ),
      ),
    );
  }
}

/// 可复制的极简等宽代码片段框（用于命令行优先空状态与配对命令展示）。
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
      padding: const EdgeInsets.fromLTRB(12, 9, 8, 9),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (caption != null && caption!.isNotEmpty) ...[
            Text(
              caption!,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: c.textTertiary,
              ),
            ),
            const SizedBox(height: 5),
          ],
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SelectableText(
                  code,
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: c.textPrimary,
                    height: 1.45,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                tooltip: '复制命令',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                padding: EdgeInsets.zero,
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
                  size: 15,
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
