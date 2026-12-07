import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../domain/agent_meta.dart';
import '../../../theme/qingya_theme.dart';

/// 统一的编码 Agent 官方图标组件（覆盖全部 26 个已支持渠道，未知渠道自动回退双字母徽标）。
///
/// 图标来源：LobeHub Icons（MIT）、Simple Icons（CC0）及各工具官方开源仓库。
class AgentIcon extends StatelessWidget {
  const AgentIcon({
    super.key,
    required this.agent,
    this.size = 16,
    this.monochromeColor,
    this.framed = false,
    this.frameSize,
    this.borderRadius,
  });

  final String agent;

  /// 图标主体逻辑尺寸（当 framed=true 且未指定 frameSize 时自动加柔和内边距）。
  final double size;

  /// 覆盖单色/currentColor 官方图标的前景色（例如选中胶囊反色或深色灵动岛场景）。
  final Color? monochromeColor;

  /// 是否外包一层柔和圆角底托（适用于订阅额度卡、详情顶栏、播报头像等场景）。
  final bool framed;

  /// 外框尺寸（默认按 size 自动计算）。
  final double? frameSize;

  /// 外框圆角半径（默认按尺寸比例计算）。
  final double? borderRadius;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final spec = agentIconSpec(agent);
    final agentColor = c.agentColor(agent);
    final resolvedInk = monochromeColor ?? c.textPrimary;

    if (spec == null) {
      return _FallbackShortCodeBadge(
        agent: agent,
        size: framed ? (frameSize ?? (size + 8)) : size,
        accent: agentColor,
        radius: borderRadius,
      );
    }

    Widget glyph;
    if (spec.isSvg) {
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
        errorBuilder: (_, __, ___) => _FallbackShortCodeBadge(
          agent: agent,
          size: size,
          accent: agentColor,
          radius: borderRadius,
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
        color: agentColor.withValues(alpha: c.isDark ? 0.16 : 0.10),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: agentColor.withValues(alpha: c.isDark ? 0.24 : 0.16),
          width: 0.7,
        ),
      ),
      child: glyph,
    );
  }
}

class _FallbackShortCodeBadge extends StatelessWidget {
  const _FallbackShortCodeBadge({
    required this.agent,
    required this.size,
    required this.accent,
    this.radius,
  });

  final String agent;
  final double size;
  final Color accent;
  final double? radius;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final r = radius ?? (size * 0.26).clamp(4.0, 8.0);
    final fontSize = (size * 0.42).clamp(7.5, 11.5);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: accent.withValues(alpha: c.isDark ? 0.22 : 0.14),
        borderRadius: BorderRadius.circular(r),
      ),
      child: Text(
        agentShortCode(agent),
        maxLines: 1,
        style: qingyaMonoStyle(
          size: fontSize,
          weight: FontWeight.w700,
          color: accent,
          height: 1.0,
        ),
      ),
    );
  }
}
