import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../domain/model_meta.dart';
import '../../../theme/qingya_theme.dart';

/// 统一的模型官方图标组件：按“系列关键字 + 厂商前缀”自动识别模型家族图标，
/// 未命中时回退至克制的通用模型微标，适配深浅色模式与选中反色场景。
class ModelIcon extends StatelessWidget {
  const ModelIcon({
    super.key,
    required this.model,
    this.size = 15,
    this.monochromeColor,
    this.fallbackColor,
    this.framed = false,
    this.frameSize,
    this.borderRadius,
  });

  final String model;
  final double size;

  /// 覆盖单色/currentColor 模型图标的前景色（如选中胶囊反色场景）。
  final Color? monochromeColor;

  /// 通用兜底图标颜色（默认跟随次级文字色）。
  final Color? fallbackColor;

  /// 是否带柔和圆角底托（适用于模型档案卡片与调用详情头部）。
  final bool framed;
  final double? frameSize;
  final double? borderRadius;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final spec = resolveModelIconSpec(model);
    final resolvedInk = monochromeColor ?? c.textPrimary;

    Widget glyph;
    if (spec == null) {
      glyph = Icon(
        Icons.auto_awesome_mosaic_outlined,
        size: (size * 0.92).clamp(11.0, 22.0),
        color: fallbackColor ?? monochromeColor ?? c.textTertiary,
      );
    } else if (spec.isSvg) {
      glyph = SvgPicture.asset(
        spec.assetPath,
        width: size,
        height: size,
        fit: BoxFit.contain,
        theme: SvgTheme(currentColor: resolvedInk),
        colorFilter: spec.isMonochrome
            ? ColorFilter.mode(resolvedInk, BlendMode.srcIn)
            : null,
        placeholderBuilder: (_) => SizedBox(width: size, height: size),
      );
    } else {
      glyph = Image.asset(
        spec.assetPath,
        width: size,
        height: size,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, __, ___) => Icon(
          Icons.auto_awesome_mosaic_outlined,
          size: (size * 0.92).clamp(11.0, 22.0),
          color: fallbackColor ?? monochromeColor ?? c.textTertiary,
        ),
      );
    }

    if (!framed) {
      return SizedBox(
        width: size,
        height: size,
        child: Center(child: glyph),
      );
    }

    final box = frameSize ?? (size + 8);
    final radius = borderRadius ?? (box * 0.26).clamp(5.0, 10.0);
    return Container(
      width: box,
      height: box,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.85 : 0.95),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: c.hairline, width: 0.7),
      ),
      child: glyph,
    );
  }
}
