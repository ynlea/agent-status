import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';

/// 轻芽温室派生视觉令牌：严格跟随当前 QingyaPalette（中性 / 石板 / 暖纸 × 深浅模式），
/// 消除硬编码木纹色值与稀有度撞色问题。
class SproutThemeTokens {
  const SproutThemeTokens({
    required this.alcoveBg,
    required this.alcoveBorder,
    required this.mullionColor,
    required this.ledgeTopStart,
    required this.ledgeTopEnd,
    required this.fasciaTop,
    required this.fasciaBottom,
    required this.fasciaBorder,
    required this.bracketColor,
    required this.plaqueBg,
    required this.plaqueBorder,
    required this.spotlightColor,
  });

  final Color alcoveBg;
  final Color alcoveBorder;
  final Color mullionColor;
  final Color ledgeTopStart;
  final Color ledgeTopEnd;
  final Color fasciaTop;
  final Color fasciaBottom;
  final Color fasciaBorder;
  final Color bracketColor;
  final Color plaqueBg;
  final Color plaqueBorder;
  final Color spotlightColor;

  factory SproutThemeTokens.of(QingyaPalette c) {
    final dark = c.isDark;
    return SproutThemeTokens(
      alcoveBg: Color.lerp(c.card, c.surfaceSubtle, dark ? 0.56 : 0.70)!,
      alcoveBorder: c.hairline.withValues(alpha: dark ? 0.85 : 0.90),
      mullionColor: dark
          ? Colors.white.withValues(alpha: 0.06)
          : c.textPrimary.withValues(alpha: 0.065),
      ledgeTopStart: dark
          ? Color.lerp(c.cardElevated, const Color(0xFF5D4C3C), 0.42)!
          : Color.lerp(c.card, const Color(0xFFE6D5BB), 0.62)!,
      ledgeTopEnd: dark
          ? Color.lerp(c.card, const Color(0xFF43362B), 0.48)!
          : Color.lerp(c.surfaceSubtle, const Color(0xFFD6BE9D), 0.64)!,
      fasciaTop: dark
          ? Color.lerp(c.cardElevated, const Color(0xFF47392D), 0.54)!
          : Color.lerp(c.surfaceSubtle, const Color(0xFFCCB28E), 0.66)!,
      fasciaBottom: dark
          ? Color.lerp(c.card, const Color(0xFF282019), 0.70)!
          : Color.lerp(c.surfaceSubtle, const Color(0xFFB59770), 0.64)!,
      fasciaBorder: dark
          ? const Color(0xFF6B5846).withValues(alpha: 0.48)
          : const Color(0xFFA88C67).withValues(alpha: 0.42),
      bracketColor: dark
          ? const Color(0xFF9C8466).withValues(alpha: 0.58)
          : const Color(0xFF8C7253).withValues(alpha: 0.52),
      plaqueBg: dark
          ? c.cardElevated.withValues(alpha: 0.88)
          : c.card.withValues(alpha: 0.94),
      plaqueBorder: c.hairline,
      spotlightColor: dark
          ? const Color(0xFFFFF4D6).withValues(alpha: 0.13)
          : const Color(0xFFFFF8E1).withValues(alpha: 0.58),
    );
  }

  /// 四档稀有度清晰分色（修复原 uncommon=primary 与 rare=device 撞色问题）。
  static Color rarityColor(QingyaPalette c, SproutRarity rarity) =>
      switch (rarity) {
        SproutRarity.common => c.done,
        SproutRarity.uncommon => c.primary,
        SproutRarity.rare => c.agentPi,
        SproutRarity.legendary => c.working,
      };

  /// 四档稀有度几何小图标（不单靠颜色传递层级，满足无障碍规范）。
  static IconData rarityIcon(SproutRarity rarity) => switch (rarity) {
        SproutRarity.common => Icons.eco_outlined,
        SproutRarity.uncommon => Icons.auto_awesome_outlined,
        SproutRarity.rare => Icons.nights_stay_outlined,
        SproutRarity.legendary => Icons.workspace_premium_outlined,
      };
}

/// 轻芽温室统一柔和标签胶囊（字号下限 11px，清晰易读）。
class SproutTagPill extends StatelessWidget {
  const SproutTagPill({
    super.key,
    required this.text,
    required this.color,
    required this.softColor,
    this.icon,
    this.borderColor,
  });

  final String text;
  final Color color;
  final Color softColor;
  final IconData? icon;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: softColor,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        border: borderColor == null
            ? null
            : Border.all(color: borderColor!, width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11.5, color: color),
            const SizedBox(width: 4),
          ],
          Text(
            text,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: color,
              height: 1.1,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
    );
  }
}

/// 四档稀有度标识（颜色 + 独立几何图标 + 中文分档名）。
class SproutRarityBadge extends StatelessWidget {
  const SproutRarityBadge({
    super.key,
    required this.rarity,
    this.muted = false,
  });

  final SproutRarity rarity;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = muted ? c.textTertiary : SproutThemeTokens.rarityColor(c, rarity);
    final bg = fg.withValues(alpha: c.isDark ? 0.16 : 0.11);
    return SproutTagPill(
      text: rarity.labelZh,
      icon: SproutThemeTokens.rarityIcon(rarity),
      color: fg,
      softColor: bg,
    );
  }
}

/// 火漆印章收录徽标（启用 assets/sprout/prop_harvest_seal.png，带落印弹性动画）。
class SproutHarvestSealBadge extends StatelessWidget {
  const SproutHarvestSealBadge({
    super.key,
    required this.animation,
    this.compact = false,
  });

  final Animation<double> animation;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return AnimatedBuilder(
      animation: animation,
      builder: (context, child) {
        final raw = animation.value.clamp(0.0, 1.0);
        final scale = raw < 1.0
            ? (1.42 - 0.42 * Curves.easeOutBack.transform(raw)).clamp(0.88, 1.5)
            : 1.0;
        final rot = raw < 1.0 ? (1.0 - raw) * -0.22 * math.sin(raw * math.pi) : 0.0;
        return Transform.rotate(
          angle: rot,
          child: Transform.scale(scale: scale, child: child),
        );
      },
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 7 : 8,
          vertical: compact ? 2.5 : 3,
        ),
        decoration: BoxDecoration(
          color: c.doneSoft,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          border: Border.all(
            color: c.done.withValues(alpha: c.isDark ? 0.34 : 0.24),
            width: 0.8,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const QingyaPropArt(
              prop: SproutPropKind.harvestSeal,
              size: 14,
            ),
            const SizedBox(width: 4),
            Text(
              '已收录',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: c.done,
                height: 1.1,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 温室天光体验切换器（实时 / 晨光 / 晴昼 / 暮霞 / 静夜）。
class SproutSkyPhaseCycleButton extends StatelessWidget {
  const SproutSkyPhaseCycleButton({
    super.key,
    required this.overridePhase,
    required this.onChanged,
  });

  final GreenhouseSkyPhase? overridePhase;
  final ValueChanged<GreenhouseSkyPhase?> onChanged;

  static const List<GreenhouseSkyPhase?> _order = [
    null,
    GreenhouseSkyPhase.morning,
    GreenhouseSkyPhase.day,
    GreenhouseSkyPhase.dusk,
    GreenhouseSkyPhase.night,
  ];

  String _label(GreenhouseSkyPhase? phase) => switch (phase) {
        null => '天光·实时',
        GreenhouseSkyPhase.morning => '晨光',
        GreenhouseSkyPhase.day => '晴昼',
        GreenhouseSkyPhase.dusk => '暮霞',
        GreenhouseSkyPhase.night => '静夜',
      };

  IconData _icon(GreenhouseSkyPhase? phase) => switch (phase) {
        null => Icons.schedule_rounded,
        GreenhouseSkyPhase.morning => Icons.wb_twilight_rounded,
        GreenhouseSkyPhase.day => Icons.wb_sunny_outlined,
        GreenhouseSkyPhase.dusk => Icons.filter_drama_outlined,
        GreenhouseSkyPhase.night => Icons.nights_stay_outlined,
      };

  void _cycle() {
    final idx = _order.indexOf(overridePhase);
    final next = _order[(idx + 1) % _order.length];
    qingyaHapticSelection();
    onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final active = overridePhase != null;
    return Tooltip(
      message: '切换温室天光氛围（点击循环：实时 / 晨光 / 晴昼 / 暮霞 / 静夜）',
      child: SproutCareChipButton(
        icon: _icon(overridePhase),
        label: _label(overridePhase),
        highlighted: active,
        accent: c.primary,
        onTap: _cycle,
      ),
    );
  }
}

/// 窗台照料栏统一柔和胶囊按钮（桌面 >= 34px、移动端 >= 40px 触控热区 + 焦点环）。
class SproutCareChipButton extends StatefulWidget {
  const SproutCareChipButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlighted = false,
    this.accent,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool highlighted;
  final Color? accent;

  @override
  State<SproutCareChipButton> createState() => _SproutCareChipButtonState();
}

class _SproutCareChipButtonState extends State<SproutCareChipButton> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final accent = widget.accent ?? c.done;
    final disabled = widget.onTap == null;
    final bg = widget.highlighted
        ? accent.withValues(alpha: c.isDark ? 0.22 : 0.13)
        : (_hovered && !disabled
            ? c.surfaceHover
            : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.72 : 0.86));
    final fg = disabled
        ? c.textTertiary
        : (widget.highlighted ? accent : c.textSecondary);
    final border = _focused
        ? c.primary
        : (widget.highlighted
            ? accent.withValues(alpha: 0.42)
            : (_hovered && !disabled ? c.cardHoverBorder : c.hairline));

    return FocusableActionDetector(
      onShowHoverHighlight: (v) => setState(() => _hovered = v),
      onShowFocusHighlight: (v) => setState(() => _focused = v),
      child: QingyaTapScale(
        onTap: widget.onTap,
        pressedScale: 0.95,
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
          child: InkWell(
            onTap: widget.onTap,
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            child: AnimatedContainer(
              duration: QingyaMotion.duration(context, QingyaMotion.micro),
              constraints: const BoxConstraints(minHeight: 34),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
                border: Border.all(
                  color: border,
                  width: _focused ? 1.6 : 0.85,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(widget.icon, size: 14, color: fg),
                  const SizedBox(width: 5),
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: fg,
                      height: 1.1,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
